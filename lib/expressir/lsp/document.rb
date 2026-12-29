# frozen_string_literal: true

require "json"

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

      attr_reader :uri, :path, :text, :file, :parse_error

      def initialize(uri:, text:, path: nil)
        @uri = uri
        @path = path || uri_path(uri)
        @text = text.to_s
        @parse_error = nil
        @session = nil
        @session_text = nil
        parse!
      end

      def update(text)
        text = text.to_s
        return if text == @text

        @text = text
        parse!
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

        return native_symbols if native_symbols_available?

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
        Expressir::Core::NATIVE_AVAILABLE &&
          ::Expressir::Core.respond_to?(:lsp_symbols)
      rescue NameError
        false
      end

      def reference_nodes
        nodes_of_type(Model::References::SimpleReference)
      end

      def declaration_nodes
        nodes_of_type(Model::ModelElement).select do |node|
          SYMBOL_KINDS.key?(node.class) && node.respond_to?(:id) && node.id
        end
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
          return offset + match.begin(0) if match
        end
        offset
      end

      def line_range(start_line, end_line)
        start_byte = line_starts[start_line - 1] || text.bytesize
        end_byte = line_end_byte(end_line - 1)
        { "start" => position(start_byte), "end" => position(end_byte) }
      end

      def byte_offset(line, character)
        start = line_starts[line]
        return nil unless start

        byte = start
        units = 0
        text.byteslice(start, line_end_byte(line) - start).to_s.each_char do |char|
          break if units >= character

          units += utf16_code_units(char)
          byte += char.bytesize
        end
        byte
      end

      private

      def parse!
        if Express::Core.incremental_session_available?
          parse_incremental!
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

      # The incremental lane (expressir-rs#254): the core session keeps
      # the engine's memo cache across edits and returns the same
      # attached + resolved wire a full core parse emits, which the
      # model is hydrated from. Each update passes the engine the byte
      # span in which the text changed since the session's source.
      def parse_incremental!
        wire =
          if @session.nil?
            @session = ::Expressir::Core::IncrementalSession.new(
              @text, @path, false
            )
            @session.wire
          else
            offset, old_length, new_length = edit_span(@session_text, @text)
            @session.apply_edit(offset, old_length, new_length, @text)
          end
        @session_text = @text
        file = Model::ExpFile.from_hash(JSON.parse(wire))
        if Array(file&.schemas).empty?
          raise Expressir::SchemaNotFoundError,
                "no schema found in (from string) (remark-only or empty input)"
        end

        file.wire_parents
        Expressir::Express::Parser.finalize_wire_model(file, @text)
        @file = file
        parsed!
      rescue StandardError => e
        @session_text = @text
        @parse_error = e
      end

      # The byte span one text becomes the other through: the common
      # prefix and suffix are kept and the differing middle is the edit
      # `[offset, old_length, new_length]` the session applies. Both ends
      # sit on UTF-8 character boundaries of both texts; offsets are
      # byte offsets into their binary copies.
      def edit_span(old_text, new_text)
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

      def position_index
        Express::NodePositionIndex.new(@file, Express::LineMap.new(@text.b))
      end

      def nodes_of_type(type)
        collector.nodes.grep(type)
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
        @line_starts ||= begin
          bytes = @text.b
          starts = [0]
          index = 0
          while (index = bytes.index("\n", index))
            starts << (index + 1)
            index += 1
          end
          starts
        end
      end

      def line_end_byte(line)
        following = line_starts[line + 1]
        following ? following - 1 : @text.bytesize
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
