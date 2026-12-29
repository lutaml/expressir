# frozen_string_literal: true

module Expressir
  module Lsp
    # Semantic token encoding for a document: lexical comments, strings and
    # words, with identifiers classified through the parsed model
    # (declarations, resolved references, scope lookups, builtins).
    class SemanticTokens
      TOKEN_TYPES = %w[
        keyword type class function variable enumMember comment string
      ].freeze
      TOKEN_MODIFIERS = %w[declaration].freeze
      DECLARATION = 1

      def initialize(workspace, document)
        @workspace = workspace
        @document = document
        @tokens = []
      end

      def result
        return { "data" => [] } unless @document.file

        build_tokens
        { "data" => encode(sorted_tokens) }
      end

      private

      def sorted_tokens
        @tokens.sort_by { |token| [token[:line], token[:character]] }
      end

      def build_tokens
        declarations = declaration_index
        references = reference_index
        SourceScanner.new(@document.text).spans.each do |span|
          case span.kind
          when :line_comment, :block_comment
            add_token(span.start_byte, span.end_byte, "comment", 0)
          when :string
            add_token(span.start_byte, span.end_byte, "string", 0)
          when :word
            type, modifiers = classify(span, declarations, references)
            add_token(span.start_byte, span.end_byte, type, modifiers) if type
          end
        end
      end

      def declaration_index
        @document.all_nodes.each_with_object({}) do |node, index|
          next unless node.respond_to?(:id) && node.id
          next unless token_type_for(node)

          offset = @document.name_offset(node)
          index[offset] ||= node
        end
      end

      def reference_index
        @document.reference_nodes.each_with_object({}) do |node, index|
          next unless node.source_offset

          index[node.source_offset] ||= node
        end
      end

      def classify(span, declarations, references)
        word = span.text
        upper = word.upcase
        return ["keyword", 0] if Syntax.keyword?(word)
        return ["function", 0] if Syntax::BUILTIN_FUNCTIONS.include?(upper)
        return ["type", 0] if Syntax::BUILTIN_TYPES.include?(upper)

        if (node = declarations[span.start_byte])
          type = token_type_for(node)
          return [type, DECLARATION] if type
        end

        if (reference = references[span.start_byte])
          resolved = @workspace.resolve_reference(@document, reference)
          target = resolved && resolved[:node]
          type = target && token_type_for(target)
          return [type, 0] if type
        end

        resolved = resolve_word(word, span.start_byte)
        type = resolved && token_type_for(resolved)
        type ? [type, 0] : nil
      end

      def token_type_for(node)
        case node
        when Model::DataTypes::EnumerationItem then "enumMember"
        when Model::Declarations::Entity then "class"
        when Model::Declarations::Type, Model::Declarations::Schema then "type"
        when Model::Declarations::Function, Model::Declarations::Procedure,
             Model::Declarations::Rule
          "function"
        when Model::Declarations::Attribute, Model::Declarations::Variable,
             Model::Declarations::Constant, Model::Declarations::Parameter
          "variable"
        end
      end

      def resolve_word(word, byte)
        scopes = @document.enclosing_scopes(byte, entries: scope_entries)
        scopes.each do |scope|
          found = begin
            scope.find(word)
          rescue StandardError
            nil
          end
          return found if found
        end
        schema = scopes.find do |scope|
          scope.is_a?(Model::Declarations::Schema)
        end
        resolved = schema && @workspace.resolve_interface(schema, word)
        return resolved[:node] if resolved && resolved[:node]

        target = @workspace.schema_by_id(word)
        target && target[:schema]
      end

      def scope_entries
        @scope_entries ||= @document.position_index.nodes.select do |entry|
          Document::SCOPE_CLASSES.any? do |klass|
            entry[:node].is_a?(klass)
          end && entry[:line] && entry[:end_line]
        end
      end

      def add_token(start_byte, end_byte, type, modifiers)
        position = @document.position(start_byte)
        line = position["line"]
        character = position["character"]
        text = @document.text.byteslice(start_byte, end_byte - start_byte)
          .to_s
        text.split("\n", -1).each_with_index do |segment, index|
          if index.positive?
            line += 1
            character = 0
          end
          add_segment(line, character, segment.delete_suffix("\r"),
                      type, modifiers)
        end
      end

      def add_segment(line, character, segment, type, modifiers)
        length = utf16_length(segment)
        return if length.zero?

        @tokens << { line: line, character: character, length: length,
                     type: type, modifiers: modifiers }
      end

      def utf16_length(string)
        string.each_char.sum { |char| char.ord > 0xFFFF ? 2 : 1 }
      end

      def encode(tokens)
        data = []
        previous_line = 0
        previous_character = 0
        tokens.each do |token|
          delta_line = token[:line] - previous_line
          delta_character = if delta_line.zero?
                              token[:character] - previous_character
                            else
                              token[:character]
                            end
          data.push(delta_line, delta_character, token[:length],
                    TOKEN_TYPES.index(token[:type]), token[:modifiers])
          previous_line = token[:line]
          previous_character = token[:character]
        end
        data
      end
    end
  end
end
