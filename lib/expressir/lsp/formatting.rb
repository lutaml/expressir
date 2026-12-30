# frozen_string_literal: true

module Expressir
  module Lsp
    # Formatting requests: the whole document (`textDocument/formatting`),
    # top-level declarations intersecting a range
    # (`textDocument/rangeFormatting`) and line re-indentation after a
    # trigger character (`textDocument/onTypeFormatting`).
    class Formatting
      TRIGGER_CHARACTERS = [";", "\n"].freeze

      OPEN_BLOCKS = %w[
        SCHEMA ENTITY TYPE FUNCTION PROCEDURE RULE CONSTANT
        SUBTYPE_CONSTRAINT LOCAL ALIAS REPEAT IF CASE
      ].freeze
      CLOSE_BLOCKS = OPEN_BLOCKS.map { |block| "END_#{block}" }.freeze
      DEDENT_KEYWORDS = %w[ELSE OTHERWISE UNTIL].freeze
      RANGE_DECLARATIONS = %i[
        entities types functions procedures rules subtype_constraints
      ].freeze

      def initialize(workspace, document)
        @workspace = workspace
        @document = document
      end

      # Whole-document formatting through PrettyFormatter, as the single
      # TextEdit replacing the full document range. The CLI provenance
      # header is omitted so editor formatting owns the source text.
      # Returns nil for an unknown or unparseable document.
      def full(options = {})
        return nil if @document.parse_error

        indent = indent_size(options)
        text = pretty_formatter(indent).format(@document.file)
        return nil if text.nil? || text.empty?

        text = indent_with_tabs(text, indent) if options["insertSpaces"] == false
        [{
          "range" => {
            "start" => { "line" => 0, "character" => 0 },
            "end" => @document.position(@document.text.bytesize),
          },
          "newText" => text,
        }]
      rescue StandardError
        nil
      end

      # Range formatting: every top-level declaration intersecting the
      # requested range is re-emitted with PrettyFormatter as a TextEdit
      # over its source span; a schema containing a selected declaration
      # yields to that declaration.
      def range(range, options = {})
        return nil unless range
        return nil if @document.parse_error

        nodes = selected_declarations(range)
        formatter = pretty_formatter(indent_size(options))
        nodes.map { |node| declaration_edit(node, formatter, options) }
      rescue StandardError
        nil
      end

      # On-type formatting: after typing `;` or a newline, re-indent the
      # line at the cursor to its lexical nesting depth. Returns a
      # single-line TextEdit or [] when the line is already aligned.
      def on_type(position, character, options = {})
        return [] unless TRIGGER_CHARACTERS.include?(character.to_s)

        line = position["line"].to_i
        end_line = @document.position(@document.text.bytesize)["line"]
        line = end_line if line > end_line
        expected = indent_for_line(line, options)
        leading = leading_whitespace(line)
        return [] if leading == expected

        [{
          "range" => {
            "start" => { "line" => line, "character" => 0 },
            "end" => { "line" => line, "character" => leading.length },
          },
          "newText" => expected,
        }]
      end

      private

      def indent_size(options)
        size = options.is_a?(Hash) ? options["tabSize"] : nil
        size.is_a?(Integer) && size.positive? ? size : 4
      end

      def pretty_formatter(indent)
        Express::PrettyFormatter.new(indent: indent, provenance: false)
      end

      def indent_with_tabs(text, width)
        text.lines.map do |line|
          leading = line[/\A */]
          next line if leading.empty?

          tabs, spaces = leading.length.divmod(width)
          "#{"\t" * tabs}#{' ' * spaces}#{line[leading.length..]}"
        end.join
      end

      def selected_declarations(range)
        candidates = declaration_nodes.select do |node|
          Ranges.intersects?(range, node_range(node))
        end
        candidates.sort_by { |node| span_length(node) }
          .each_with_object([]) do |node, kept|
            kept << node unless kept.any? { |smaller| contains_node?(node, smaller) }
          end
      end

      def declaration_nodes
        @document.schemas.flat_map do |schema|
          RANGE_DECLARATIONS.flat_map { |collection| Array(schema.public_send(collection)) }
        end
      end

      def declaration_edit(node, formatter, options)
        start = node.source_offset.to_i
        length = span_length(node)
        original = @document.text.byteslice(start, length).to_s
        text = formatter.format(node)
        text = indent_with_tabs(text, indent_size(options)) if options["insertSpaces"] == false
        trailing = original[/\n+\z/].to_s
        text = "#{text}#{trailing}" if !trailing.empty? && !text.end_with?(trailing)
        { "range" => @document.range(start, length), "newText" => text }
      end

      def node_range(node)
        @document.range(node.source_offset.to_i, span_length(node))
      end

      def contains_node?(outer, inner)
        outer_start = outer.source_offset.to_i
        inner_start = inner.source_offset.to_i
        outer_start <= inner_start &&
          inner_start + span_length(inner) <= outer_start + span_length(outer)
      end

      def span_length(node)
        length = node.respond_to?(:source_length) ? node.source_length.to_i : 0
        return length if length.positive?

        node.respond_to?(:source) && node.source ? node.source.to_s.bytesize : 1
      end

      def indent_for_line(line, options)
        depth = 0
        first_word = nil
        word_tokens.each do |token|
          token_line = @document.position(token.start_byte)["line"]
          word = token.text.upcase
          if token_line < line
            depth = apply_word(depth, word)
          elsif token_line == line && first_word.nil?
            first_word = word
          end
        end
        depth = dedent_for_first_word(depth, first_word)
        indent_string(depth, options)
      end

      def apply_word(depth, word)
        if OPEN_BLOCKS.include?(word)
          depth + block_indent(word)
        elsif CLOSE_BLOCKS.include?(word)
          [depth - block_indent(opener_for(word)), 0].max
        else
          depth
        end
      end

      def dedent_for_first_word(depth, first_word)
        return depth unless first_word

        if CLOSE_BLOCKS.include?(first_word)
          depth -= block_indent(opener_for(first_word))
        elsif DEDENT_KEYWORDS.include?(first_word)
          depth -= 1
        end
        [depth, 0].max
      end

      # The schema's declarations sit at column 0 in the pretty format;
      # every other block indents its body one level.
      def block_indent(word)
        word == "SCHEMA" ? 0 : 1
      end

      def opener_for(closer)
        closer.delete_prefix("END_")
      end

      def indent_string(depth, options)
        width = indent_size(options)
        return "\t" * depth if options["insertSpaces"] == false

        " " * (depth * width)
      end

      def leading_whitespace(line)
        @document.text.lines[line].to_s[/\A[ \t]*/].to_s
      end

      def word_tokens
        @word_tokens ||= SourceScanner.new(@document.text).spans
          .select { |span| span.kind == :word }
      end
    end
  end
end
