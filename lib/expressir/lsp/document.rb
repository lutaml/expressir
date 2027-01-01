# frozen_string_literal: true

module Expressir
  module Lsp
    # An open document: source text, last good AST, and the LSP position
    # translations that the protocol needs. Offsets crossing the boundary
    # are byte offsets into the UTF-8 text; LSP positions are 0-based
    # UTF-16 line/character pairs.
    class Document
      IDENTIFIER = /[A-Za-z][A-Za-z0-9_]*/
      NAME_WINDOW = 1024

      Token = Struct.new(:text, :start_byte, :byte_length, keyword_init: true) do
        def end_byte
          start_byte + byte_length
        end
      end

      SYMBOL_KINDS = {
        Model::Declarations::Schema => 3,     # Namespace
        Model::Declarations::Entity => 5,     # Class
        Model::Declarations::Type => 26,      # TypeParameter
        Model::Declarations::Function => 12,  # Function
        Model::Declarations::Procedure => 6,  # Method
        Model::Declarations::Rule => 11,      # Interface
        Model::Declarations::Constant => 14,  # Constant
        Model::Declarations::Attribute => 8,  # Field
        Model::Declarations::Variable => 13,  # Variable
      }.freeze

      # Declaration node classes that open a lexical scope.
      SCOPE_CLASSES = [
        Model::Declarations::Schema,
        Model::Declarations::Entity,
        Model::Declarations::Type,
        Model::Declarations::Function,
        Model::Declarations::Procedure,
        Model::Declarations::Rule,
      ].freeze

      attr_reader :uri, :path, :text, :file, :parse_error

      # `parse: false` builds a text-only document for position/range math
      # (byte_offset, position, range) without parsing the model.
      def initialize(uri:, text:, path: nil, parse: true)
        @uri = uri
        @path = path || uri_path(uri)
        @text = text.to_s
        @parse_error = nil
        @session = nil
        @session_text = nil
        @position_index = nil
        @symbols = nil
        parse! if parse
      end

      def update(text)
        text = text.to_s
        return if text == @text

        @text = text
        parse!(incremental: true)
      end

      # Moves the document to a new URI/path after a workspace file
      # rename; the text and parsed tree are unchanged. A native
      # incremental session is dropped: its model wire carries the old
      # path (file/base_path wiring).
      def relocate(uri:, path:)
        @uri = uri
        @path = path
        reset_session!
      end

      # Apply a sequence of LSP contentChanges to the document text and
      # return the resulting text. A change with a range splices its text
      # over the UTF-16 range of the evolving text, so later changes see
      # the result of earlier ones; a change without a range replaces the
      # whole document (full-sync clients).
      def apply_content_changes(changes)
        Array(changes).reduce(@text) do |current, change|
          replacement = change["text"].to_s
          range = change["range"]
          next replacement unless range

          start_byte = byte_offset_in(current, range.dig("start", "line"),
                                      range.dig("start", "character"))
          end_byte = byte_offset_in(current, range.dig("end", "line"),
                                    range.dig("end", "character"))
          next current unless start_byte && end_byte

          start_byte, end_byte = end_byte, start_byte if start_byte > end_byte
          current.byteslice(0, start_byte).to_s + replacement +
            current.byteslice(end_byte, current.bytesize - end_byte).to_s
        end
      end

      def schemas
        Array(@file&.schemas)
      end

      def schema_containing(byte)
        schemas.select { |schema| schema.source_offset.to_i <= byte }
          .max_by(&:source_offset)
      end

      def symbols
        return [] unless @file

        # Symbols are a pure function of the last good parse: build them
        # once per document version (the index walk and the range math
        # allocate per row, and workspace/symbol re-reads every open
        # document per request).
        @symbols ||= native_symbols_available? ? native_symbols : model_symbols
      end

      # The model-walk symbol lane over the position index.
      def model_symbols
        position_index.nodes.filter_map do |entry|
          node = entry[:node]
          kind = SYMBOL_KINDS[node.class]
          next unless kind && node.respond_to?(:id) && node.id && entry[:line]

          {
            "name" => node.id.to_s,
            "kind" => kind,
            "range" => line_range(entry[:line], entry[:end_line] || entry[:line]),
            "selectionRange" => range_for(node),
          }
        end
      end

      # The native symbol rows (#646): the engine produces the walk's
      # facts (name, kind, span lines, selection byte + length); the
      # LSP shapes stay ruby-side.
      def native_symbols
        Expressir::Express::Core.lsp_symbols(@text).filter_map do |row|
          start_line = row["span_line"]
          next unless start_line

          sel_start = row["sel_start"]
          {
            "name" => row["name"],
            "kind" => row["kind"],
            "range" => line_range(start_line, row["span_end_line"] || start_line),
            "selectionRange" => range(sel_start, row["sel_len"] || 1),
          }
        end
      end

      def native_symbols_available?
        Express::Core.bind?(:lsp_symbols)
      end

      def reference_nodes
        return [] unless @file

        @reference_nodes ||= nodes_of_type(Model::References::SimpleReference)
      end

      def declaration_nodes
        return [] unless @file

        @declaration_nodes ||= nodes_of_type(Model::ModelElement).select do |node|
          SYMBOL_KINDS.key?(node.class) && node.respond_to?(:id) && node.id
        end
      end

      # Declaration nodes keyed by the byte offset of their identifier
      # (the same offset #name_offset resolves: attributes select at
      # their capture start, every other declaration at its id token),
      # in declaration visit order. Built once per document version so
      # target resolution reads a hash instead of re-running the window
      # match over every declaration on each request.
      def declarations_at(offset)
        declaration_offset_index[offset] || []
      end

      def declaration_at(offset, name)
        declarations_at(offset).find do |node|
          node.id.to_s.casecmp?(name)
        end
      end

      # The first reference node whose capture starts at `offset`.
      def reference_at(offset)
        reference_offset_index[offset]
      end

      # Every model node in the parsed tree, in visit order.
      def all_nodes
        return [] unless @file

        collector.nodes
      end

      def token_at(position)
        byte = byte_offset(position["line"], position["character"])
        return nil unless byte

        line_start = line_starts[position["line"]]
        line_text = text.byteslice(line_start,
                                   line_end_byte(position["line"]) - line_start)
        column = byte - line_start
        matches = line_text.to_s.b.to_enum(:scan, IDENTIFIER)
        matches.each do
          match = Regexp.last_match
          next unless column.between?(match.begin(0), match.end(0))

          return Token.new(text: match[0],
                           start_byte: line_start + match.begin(0),
                           byte_length: match[0].bytesize)
        end
        nil
      end

      def position(byte)
        byte = 0 if byte.nil? || byte.negative?
        byte = text.bytesize if byte > text.bytesize
        line = line_starts.bsearch_index { |start| start > byte }
        line = line ? line - 1 : line_starts.length - 1
        prefix = text.byteslice(line_starts[line], byte - line_starts[line]).to_s
        { "line" => line, "character" => utf16_length(prefix) }
      end

      def range(start_byte, length)
        { "start" => position(start_byte),
          "end" => position(start_byte + length) }
      end

      def range_for(node)
        length = node.respond_to?(:id) && node.id ? node.id.to_s.bytesize : 1
        range(name_offset(node), length)
      end

      def name_offset(node)
        offset = node.source_offset.to_i
        return offset if node.is_a?(Model::Declarations::Attribute)

        if node.respond_to?(:id) && node.id
          window = text.byteslice(offset, NAME_WINDOW).to_s
          match = /\b#{Regexp.escape(node.id.to_s)}\b/i.match(window)
          return offset + match.pre_match.bytesize if match
        end
        offset
      end

      def line_range(start_line, end_line)
        start_byte = line_starts[start_line - 1] || text.bytesize
        end_byte = line_end_byte(end_line - 1)
        { "start" => position(start_byte), "end" => position(end_byte) }
      end

      # Line-keyed node index over the parsed model, shared by LSP
      # features that need enclosing scopes or spans.
      def position_index
        @position_index ||= Express::NodePositionIndex.new(@file, Express::LineMap.new(@text.b))
      end

      # Scope-capable declaration nodes enclosing the byte offset,
      # innermost first. `entries` optionally supplies a precomputed
      # position-index node list to avoid rebuilding the index per query.
      def enclosing_scopes(byte, entries: nil)
        return [] unless @file

        line = position(byte)["line"] + 1
        source = entries || position_index.nodes
        scopes = source.filter_map do |entry|
          node = entry[:node]
          next unless SCOPE_CLASSES.any? { |klass| node.is_a?(klass) }
          next unless entry[:line] && entry[:end_line]
          next unless line.between?(entry[:line], entry[:end_line])
          next if entry[:position] && entry[:position] > byte

          node
        end
        scopes.uniq.sort_by { |node| -depth(node) }
      end

      def byte_offset(line, character)
        byte_offset_in(@text, line, character)
      end

      private

      def byte_offset_in(source, line, character)
        return nil if line.nil? || character.nil?

        starts = line_starts_for(source)
        line = starts.length - 1 if line >= starts.length
        line = 0 if line.negative?
        character = 0 if character.negative?
        start = starts[line]

        byte = start
        units = 0
        source.byteslice(start, line_end_byte_for(source, starts, line) - start)
          .to_s.each_char do |char|
          break if units >= character

          units += utf16_code_units(char)
          byte += char.bytesize
        end
        byte
      end

      def parse!(incremental: false)
        @position_index = nil
        @symbols = nil
        @declaration_nodes = nil
        @reference_nodes = nil
        @declaration_offset_index = nil
        @reference_offset_index = nil
        if Express::Core.bind?(:parse_to_model_attached)
          parse_native!(incremental: incremental)
        else
          parse_fully!
        end
      end

      def parse_fully!
        @file = Expressir::Express::Parser.from_exp(@text,
                                                    include_source: true)
        parsed!
      rescue StandardError => e
        @parse_error = e
      end

      def parsed!
        @collector = nil
        @line_starts = nil
        @parse_error = nil
      end

      # The native lane: the extension builds the model directly from
      # the parsed tree — Core.parse_to_model_attached runs the parsed
      # tree's wire through Serializable.instantiate in Rust, with the
      # remarks already attached, so neither a JSON wire round trip nor
      # the lutaml from_hash hydration runs in Ruby (they cost more
      # than the native parse saved on a single document; expressir#1002).
      # On an update the document first tries its edit-aware
      # Core::IncrementalSession (expressir#1030): the minimal
      # single-span edit is re-parsed incrementally and hydrated by the
      # same Rust path, so no wire round trip reappears; any edit the
      # session cannot take falls back to the fresh full parse. The
      # Ruby-side post-parse passes match the parser lanes: parent
      # pointers, reference resolution, the remark-aware source-slice
      # extension (#712) and the file-header remark transfer.
      def parse_native!(incremental: false)
        file = (incremental && native_incremental_model) ||
          Express::Core.parse_to_model_attached(@text, @path)
        if Array(file&.schemas).empty?
          raise Expressir::SchemaNotFoundError,
                "no schema found in (from string) (remark-only or empty input)"
        end

        file.wire_parents
        Expressir::Express::ResolveReferencesModelVisitor.new.visit(file)
        Expressir::Express::RemarkAttacher.extend_source_slices(file, @text)
        Expressir::Express::Parser.finalize_wire_model(file, @text)
        @file = file
        parsed!
      rescue StandardError => e
        reset_session!
        @parse_error = e
      end

      # The incremental fast lane (expressir#1030): the document keeps
      # one native Core::IncrementalSession over its text once an edit
      # arrives. The first edit after a cold open (or after a fallback
      # parse) seeds the session with a native parse of the new text;
      # every later edit is reduced to the minimal single-span byte edit
      # between the session's text and the new one (common prefix +
      # suffix) and re-parsed by the edit-aware VM session, which
      # hydrates the edited tree straight into the Ruby model. Returns
      # nil whenever the session cannot take the edit — an older
      # extension without the attached-edit bind, a session without a
      # tree, a text pair with no anchored single-span edit, or any
      # error — so the caller runs a fresh full parse.
      def native_incremental_model
        return nil unless Express::Core.incremental_attached_available?

        if @session
          incremental_edit_model
        else
          fresh_incremental_model
        end
      rescue StandardError
        reset_session!
        nil
      end

      # The first edit after a cold open or a fallback parse: a full
      # native parse through the session's `attached` model, leaving the
      # session seeded for the edits that follow.
      def fresh_incremental_model
        session = ::Expressir::Core::IncrementalSession.new(@text, @path, false)
        model = session.attached
        @session = session
        @session_text = @text
        model
      end

      def incremental_edit_model
        return reset_session! if @session_text.nil?
        return reset_session! unless @session.has_tree?

        span = edit_span(@session_text, @text)
        return reset_session! unless span

        offset, old_length, new_length = span
        model = @session.apply_edit_attached(offset, old_length, new_length,
                                             @text)
        @session_text = @text
        model
      end

      def reset_session!
        @session = nil
        @session_text = nil
        nil
      end

      # The single-span byte edit turning `old_text` into `new_text`: the
      # common prefix and suffix stay, and the differing middle is the
      # `[offset, old_length, new_length]` the native session applies.
      # Both ends sit on UTF-8 character boundaries of both texts.
      # Returns nil when no anchored single-span edit exists: identical
      # texts, invalid encodings, or a replacement sharing neither a
      # prefix nor a suffix (a whole-document swap, parsed fresh).
      def edit_span(old_text, new_text)
        return nil if old_text == new_text
        return nil unless old_text.valid_encoding? && new_text.valid_encoding?

        old_bytes = old_text.b
        new_bytes = new_text.b
        limit = [old_bytes.bytesize, new_bytes.bytesize].min
        prefix = 0
        prefix += 1 while prefix < limit &&
            old_bytes.getbyte(prefix) == new_bytes.getbyte(prefix)
        prefix = trim_prefix(old_text, new_text, prefix)

        suffix_limit = limit - prefix
        suffix = 0
        suffix += 1 while suffix < suffix_limit &&
            old_bytes.getbyte(old_bytes.bytesize - 1 - suffix) ==
                new_bytes.getbyte(new_bytes.bytesize - 1 - suffix)
        suffix = trim_suffix(old_text, new_text, suffix)
        return nil if prefix.zero? && suffix.zero?

        [prefix,
         old_bytes.bytesize - prefix - suffix,
         new_bytes.bytesize - prefix - suffix]
      end

      def trim_prefix(old_text, new_text, prefix)
        prefix -= 1 while prefix.positive? &&
            !(old_text.byteslice(0, prefix).valid_encoding? &&
              new_text.byteslice(0, prefix).valid_encoding?)
        prefix
      end

      def trim_suffix(old_text, new_text, suffix)
        suffix -= 1 while suffix.positive? &&
            !(old_text.byteslice(old_text.bytesize - suffix, suffix)
                .valid_encoding? &&
              new_text.byteslice(new_text.bytesize - suffix, suffix)
                .valid_encoding?)
        suffix
      end

      def declaration_offset_index
        @declaration_offset_index ||= declaration_nodes.each_with_object({}) do |node, index|
          (index[name_offset(node)] ||= []) << node
        end
      end

      def reference_offset_index
        @reference_offset_index ||= reference_nodes.each_with_object({}) do |node, index|
          offset = node.source_offset
          index[offset] = node if offset && !index.key?(offset)
        end
      end

      def nodes_of_type(type)
        collector.nodes.grep(type)
      end

      def depth(node)
        count = 0
        current = node
        while current
          count += 1
          current = current.parent
        end
        count
      end

      def collector
        @collector ||= Collector.new.tap { |instance| instance.visit(@file) }
      end

      class Collector < Express::ModelVisitor
        attr_reader :nodes

        def initialize
          super
          @nodes = []
        end

        def visit(node)
          @nodes << node
          super
        end
      end

      def line_starts
        @line_starts ||= line_starts_for(@text)
      end

      def line_starts_for(source)
        bytes = source.b
        starts = [0]
        index = 0
        while (index = bytes.index("\n", index))
          starts << (index + 1)
          index += 1
        end
        starts
      end

      def line_end_byte(line)
        line_end_byte_for(@text, line_starts, line)
      end

      def line_end_byte_for(source, starts, line)
        following = starts[line + 1]
        following ? following - 1 : source.bytesize
      end

      def utf16_length(string)
        string.each_char.sum { |char| utf16_code_units(char) }
      end

      def utf16_code_units(char)
        char.ord > 0xFFFF ? 2 : 1
      end

      def uri_path(uri)
        uri.to_s.delete_prefix("file://")
      end
    end
  end
end
