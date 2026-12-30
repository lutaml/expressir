# frozen_string_literal: true

module Expressir
  module Lsp
    # `textDocument/codeAction` and `codeAction/resolve`: parse-error
    # quick fixes (insert the missing END_<kind> terminators of unclosed
    # declarations), dialect quick fixes (rewrite a deprecated inline
    # SUPERTYPE OF constraint as a SUBTYPE_CONSTRAINT declaration) and
    # checker quick fixes (rename WHERE labels to the WR<n> pattern).
    # The model-derived fixes answer with `data` and compute their edit
    # in `codeAction/resolve`; the text-derived parse fix is immediate.
    class CodeActions
      DIALECT_KIND = "dialect_inline_supertype"
      WHERE_KIND = "where_label"

      # Declaration and statement block keywords with their closing
      # keyword: the lexical balance the parse-error fix walks.
      BLOCKS = {
        "SCHEMA" => "END_SCHEMA",
        "ENTITY" => "END_ENTITY",
        "TYPE" => "END_TYPE",
        "FUNCTION" => "END_FUNCTION",
        "PROCEDURE" => "END_PROCEDURE",
        "RULE" => "END_RULE",
        "CONSTANT" => "END_CONSTANT",
        "SUBTYPE_CONSTRAINT" => "END_SUBTYPE_CONSTRAINT",
        "LOCAL" => "END_LOCAL",
        "ALIAS" => "END_ALIAS",
        "REPEAT" => "END_REPEAT",
        "IF" => "END_IF",
        "CASE" => "END_CASE",
      }.freeze
      CLOSERS = BLOCKS.values.to_h { |closer| [closer, true] }.freeze
      WHITESPACE_BYTES = [32, 9, 10, 13].freeze
      HORIZONTAL_SPACE_BYTES = [32, 9].freeze

      def initialize(workspace, document)
        @workspace = workspace
        @document = document
      end

      def actions(range, context)
        return [] if excluded_by_only?(context["only"])

        requested = range || whole_document_range
        diagnostics = Array(context["diagnostics"])
        [
          *parse_error_actions(requested),
          *dialect_actions(requested, diagnostics),
          *where_label_actions(requested, diagnostics),
        ]
      end

      def resolve(action)
        data = action["data"]
        edits = case data.is_a?(Hash) && data["kind"]
                when DIALECT_KIND then resolve_dialect(data)
                when WHERE_KIND then resolve_where_label(data)
                end
        return action unless edits

        action.merge("edit" => { "changes" => { @document.uri => edits } })
      end

      private

      def excluded_by_only?(only)
        kinds = Array(only)
        kinds.any? &&
          kinds.none? { |kind| kind == "quickfix" || kind.to_s.start_with?("quickfix.") }
      end

      def whole_document_range
        end_position = @document.position(@document.text.bytesize)
        { "start" => { "line" => 0, "character" => 0 }, "end" => end_position }
      end

      def bytes
        @bytes ||= @document.text.b
      end

      # ---- parse error: missing END_<kind> ----

      def parse_error_actions(requested)
        error = @document.parse_error
        return [] unless error

        line = error_line_index(error)
        return [] unless line
        return [] unless Ranges.within_position?(requested, error_position(error, line))

        missing = missing_blocks(line)
        return [] if missing.empty?

        edit = missing_terminator_edit(line, missing)
        [{
          "title" => "Insert missing #{closers_text(missing)}",
          "kind" => "quickfix",
          "isPreferred" => true,
          "edit" => { "changes" => { @document.uri => [edit] } },
        }]
      end

      def error_position(error, line)
        message = error.message.to_s
        byte = message[/byte offset (\d+)/, 1] || message[/position:\s*(\d+)/, 1]
        return @document.position(byte.to_i) if byte

        { "line" => line, "character" => 0 }
      end

      def error_line_index(error)
        message = error.message.to_s
        byte = message[/byte offset (\d+)/, 1] || message[/position:\s*(\d+)/, 1]
        return @document.position(byte.to_i)["line"] if byte

        line = message[/line (\d+)/, 1]
        line && [line.to_i - 1, 0].max
      end

      # Walks the words before the error line with a keyword stack and
      # returns the unclosed block openers, innermost first. A closer on
      # the error line itself closes its matching opener and is not
      # reported as missing.
      def missing_blocks(error_line)
        stack = []
        word_tokens.each do |token|
          line = line_of(token.start_byte)
          break if line >= error_line

          word = token.text.upcase
          if BLOCKS.key?(word)
            stack << [word, line]
          elsif CLOSERS.key?(word)
            pop_block(stack, word)
          end
        end
        drop_present_closer(stack, error_line)
        stack.reverse
      end

      def pop_block(stack, closer)
        opener = BLOCKS.key(closer)
        index = stack.rindex { |entry| entry.first == opener }
        stack.slice!(index..) if index
      end

      def drop_present_closer(stack, error_line)
        first = word_tokens.find { |token| line_of(token.start_byte) == error_line }
        return unless first && CLOSERS.key?(first.text.upcase)

        opener = BLOCKS.key(first.text.upcase)
        stack.reject! { |entry| entry.first == opener }
      end

      def missing_terminator_edit(error_line, missing)
        closers = missing.map do |open, opening_line|
          "#{line_indent(opening_line)}#{BLOCKS[open]};"
        end
        end_position = @document.position(@document.text.bytesize)
        return append_terminators_edit(end_position, closers) if error_line >= end_position["line"]

        new_text = "#{closers.join("\n")}\n"
        position = { "line" => error_line, "character" => 0 }
        { "range" => { "start" => position, "end" => position },
          "newText" => new_text }
      end

      def append_terminators_edit(end_position, closers)
        separator = @document.text.empty? || @document.text.end_with?("\n") ? "" : "\n"
        { "range" => { "start" => end_position, "end" => end_position },
          "newText" => "#{separator}#{closers.join("\n")}\n" }
      end

      def closers_text(missing)
        missing.map { |open, _| BLOCKS[open] }.join(", ")
      end

      def line_indent(line)
        @document.text.lines[line].to_s[/\A[ \t]*/].to_s
      end

      def word_tokens
        @word_tokens ||= SourceScanner.new(@document.text).spans
          .select { |span| span.kind == :word }
      end

      def line_of(byte)
        @lines_by_byte ||= {}
        @lines_by_byte[byte] ||= @document.position(byte)["line"]
      end

      # ---- dialect: inline SUPERTYPE OF constraint ----

      def dialect_actions(requested, diagnostics)
        @document.schemas.flat_map do |schema|
          Array(schema.entities).filter_map do |entity|
            next unless deprecated_inline_supertype?(entity)

            range = node_range(entity)
            next unless Ranges.intersects?(requested, range) ||
              diagnostic_mentions?(diagnostics, "#{entity.id}:")

            dialect_action(entity)
          end
        end
      end

      def dialect_action(entity)
        {
          "title" => "Convert inline SUPERTYPE OF constraint on #{entity.id} " \
                     "to SUBTYPE_CONSTRAINT",
          "kind" => "quickfix",
          "isPreferred" => true,
          "data" => { "kind" => DIALECT_KIND, "uri" => @document.uri,
                      "path" => entity.path.to_s },
        }
      end

      def deprecated_inline_supertype?(entity)
        expression = entity.supertype_expression
        expression.is_a?(Model::SupertypeExpressions::OneofSupertypeExpression) ||
          expression.is_a?(Model::SupertypeExpressions::BinarySupertypeExpression)
      end

      def resolve_dialect(data)
        entity = node_by_path(data["path"])
        return nil unless entity.is_a?(Model::Declarations::Entity)

        inline_supertype_edits(entity)
      end

      # Two edits: drop `SUPERTYPE OF (...)` from the entity head and
      # insert the equivalent SUBTYPE_CONSTRAINT declaration before the
      # schema's END_SCHEMA.
      def inline_supertype_edits(entity)
        schema = schema_of(entity)
        return nil unless schema

        head_start = entity.source_offset.to_i
        head_end = bytes.index(";", head_start)
        return nil unless head_end

        head = bytes.byteslice(head_start, head_end - head_start).to_s
        match = /SUPERTYPE\s+OF\s*/in.match(head)
        return nil unless match

        keyword_start = head_start + match.begin(0)
        open = open_paren_after(head_start + match.end(0))
        return nil unless open

        close = matching_paren(open)
        return nil unless close

        expression = utf8(bytes.byteslice(open + 1, close - open - 1).to_s.strip)
        removal_start = trim_spaces_back(keyword_start, head_start)
        insertion = subtype_constraint_text(schema, entity, expression)
        insert_at = schema_end_line_start(schema)
        return nil unless insert_at

        [
          { "range" => @document.range(removal_start, close + 1 - removal_start),
            "newText" => "" },
          { "range" => @document.range(insert_at, 0), "newText" => "#{insertion}\n" },
        ]
      end

      def open_paren_after(position)
        cursor = position
        cursor += 1 while whitespace_byte?(cursor)
        bytes.getbyte(cursor) == 40 ? cursor : nil
      end

      def matching_paren(open)
        depth = 0
        cursor = open
        while cursor < bytes.bytesize
          case bytes.getbyte(cursor)
          when 40 then depth += 1
          when 41
            depth -= 1
            return cursor if depth.zero?
          end
          cursor += 1
        end
        nil
      end

      def whitespace_byte?(position)
        WHITESPACE_BYTES.include?(bytes.getbyte(position))
      end

      def trim_spaces_back(position, floor)
        cursor = position
        cursor -= 1 while cursor > floor &&
            HORIZONTAL_SPACE_BYTES.include?(bytes.getbyte(cursor - 1))
        cursor
      end

      def subtype_constraint_text(schema, entity, expression)
        label = unique_constraint_label(schema, entity)
        [
          "SUBTYPE_CONSTRAINT #{label} FOR #{entity.id};",
          "  #{expression};",
          "END_SUBTYPE_CONSTRAINT;",
        ].join("\n")
      end

      def unique_constraint_label(schema, entity)
        taken = Array(schema.subtype_constraints).map { |constraint| constraint.id.to_s.downcase }
        base = "#{entity.id}_constraint"
        label = base
        suffix = 2
        while taken.include?(label.downcase)
          label = "#{base}_#{suffix}"
          suffix += 1
        end
        label
      end

      def schema_end_line_start(schema)
        start = schema.source_offset.to_i
        depth = 0
        word_tokens.each do |token|
          next if token.start_byte < start

          word = token.text.upcase
          depth += 1 if word == "SCHEMA"
          next unless word == "END_SCHEMA"

          depth -= 1
          return line_start_byte(token.start_byte) if depth.zero?
        end
        nil
      end

      def line_start_byte(byte)
        newline = bytes.rindex("\n", byte)
        newline ? newline + 1 : 0
      end

      # ---- checker: WHERE label naming ----

      def where_label_actions(requested, diagnostics)
        where_containers.flat_map do |container|
          where_rule_actions(container, requested, diagnostics)
        end
      end

      def where_containers
        @document.schemas.flat_map do |schema|
          [*Array(schema.entities), *Array(schema.types), *Array(schema.rules)]
        end
      end

      def where_rule_actions(container, requested, diagnostics)
        rules = Array(container.where_rules).select { |rule| rule.respond_to?(:id) }
        labels = rules.map { |rule| rule.id.to_s.upcase }
        rules.filter_map do |rule|
          label = rule.id.to_s
          next if label.empty? || label.match?(/\AWR\d+\z/i)

          range = where_label_range(rule)
          next unless range && (Ranges.intersects?(requested, range) ||
            diagnostic_mentions?(diagnostics, "'#{label}'"))

          expected = next_where_label(labels)
          {
            "title" => "Rename WHERE label '#{label}' to #{expected}",
            "kind" => "quickfix",
            "isPreferred" => true,
            "data" => { "kind" => WHERE_KIND, "uri" => @document.uri,
                        "path" => rule.path.to_s, "label" => expected },
          }
        end
      end

      def next_where_label(labels)
        number = 1
        number += 1 while labels.include?("WR#{number}")
        "WR#{number}"
      end

      def where_label_range(rule)
        label = rule.id.to_s
        start = rule.source_offset.to_i
        window = bytes.byteslice(start, [span_length(rule), label.bytesize + 64].max).to_s
        pattern = Regexp.new("\\b#{Regexp.escape(label)}\\b".b,
                             Regexp::IGNORECASE | Regexp::NOENCODING)
        match = pattern.match(window)
        return @document.range(start + match.begin(0), match[0].bytesize) if match

        @document.range(start, label.bytesize)
      end

      def resolve_where_label(data)
        rule = node_by_path(data["path"])
        return nil unless rule.is_a?(Model::Declarations::WhereRule)

        [{ "range" => where_label_range(rule), "newText" => data["label"].to_s }]
      end

      # ---- shared node helpers ----

      def diagnostic_mentions?(diagnostics, token)
        diagnostics.any? { |diagnostic| diagnostic["message"].to_s.include?(token) }
      end

      def node_by_path(path)
        @document.all_nodes.find do |node|
          node.respond_to?(:path) && node.path.to_s == path.to_s
        end
      end

      def node_range(node)
        @document.range(node.source_offset.to_i, span_length(node))
      end

      def span_length(node)
        length = node.respond_to?(:source_length) ? node.source_length.to_i : 0
        return length if length.positive?

        node.respond_to?(:source) && node.source ? node.source.to_s.bytesize : 1
      end

      def schema_of(node)
        current = node.parent
        current = current.parent while current && !current.is_a?(Model::Declarations::Schema)
        current
      end

      def utf8(text)
        text.dup.force_encoding(Encoding::UTF_8)
      end
    end
  end
end
