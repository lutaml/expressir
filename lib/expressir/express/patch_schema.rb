# frozen_string_literal: true

module Expressir
  module Express
    # The eengine `--patch` applier (eengine parity):
    # plugins/p11/top-level.lisp `patch-schema`. A patch document is a
    # `PATCH_SCHEMA patch_id TARGET schema_id;` body (or a plain
    # schema body) holding, in order:
    #
    #   DELETE <kind> <name>;              — remove the declaration
    #   RENAME <kind> <name> AS <new>;     — rename it in place
    #   <any full declaration>             — replace-or-add
    #   CONSTANT <id> : <type> := <expr>;  — replace-or-add constant
    #
    # Names match case-insensitively and the kind must match exactly
    # (eengine errors when a DELETE/RENAME target is missing).
    class PatchSchema
      KINDS = %w[CONSTANT TYPE ENTITY SUBTYPE_CONSTRAINT FUNCTION RULE
                 PROCEDURE].freeze

      COLLECTIONS = {
        "CONSTANT" => :constants,
        "TYPE" => :types,
        "ENTITY" => :entities,
        "SUBTYPE_CONSTRAINT" => :subtype_constraints,
        "FUNCTION" => :functions,
        "RULE" => :rules,
        "PROCEDURE" => :procedures,
      }.freeze

      END_KEYWORDS = {
        "TYPE" => "END_TYPE",
        "ENTITY" => "END_ENTITY",
        "FUNCTION" => "END_FUNCTION",
        "PROCEDURE" => "END_PROCEDURE",
        "RULE" => "END_RULE",
        "SUBTYPE_CONSTRAINT" => "END_SUBTYPE_CONSTRAINT",
      }.freeze

      class Error < StandardError; end

      # Applies the patch text to the schema (found by the TARGET id
      # in the repository, or the sole schema when absent). Mutates
      # the repository's schema in place and returns it.
      def self.apply(repository, patch_text)
        commands = Parser.new(patch_text).parse
        target = commands[:target]
        schema = if target
                   repository.schemas.find { |s| s.id.casecmp(target).zero? }
                 else
                   repository.schemas.first
                 end
        raise Error, "no schema#{" '#{target}'" if target} in the repository" unless schema

        new(schema).apply(commands[:items])
        schema
      end

      def initialize(schema)
        @schema = schema
      end

      def apply(items)
        items.each { |item| apply_item(item) }
        @schema
      end

      private

      def apply_item(item)
        case item[:op]
        when :delete
          collection = @schema.public_send(COLLECTIONS.fetch(item[:kind]))
          decl = find_by_name(collection, item[:name])
          raise Error, "the #{item[:kind]} #{item[:name]} was not found" unless decl

          collection.delete(decl)
        when :rename
          collection = @schema.public_send(COLLECTIONS.fetch(item[:kind]))
          decl = find_by_name(collection, item[:name])
          raise Error, "the #{item[:kind]} #{item[:name]} was not found" unless decl

          decl.id = item[:new_name]
        when :declaration
          collection = @schema.public_send(COLLECTIONS.fetch(item[:kind]))
          existing = find_by_name(collection, item[:decl].id)
          collection.delete(existing) if existing
          # eengine pushes the replacement to the front of the
          # declarations list.
          collection.unshift(item[:decl])
        end
      end

      def find_by_name(collection, name)
        collection.find { |d| d.id.casecmp(name).zero? }
      end

      # The patch-text scanner: string- and comment-aware; commands
      # are one-liners, declarations capture to their END keyword.
      class Parser
        attr_reader :source

        def initialize(source)
          @source = source
          @pos = 0
        end

        def parse
          result = { target: nil, items: [] }
          skip_trivia
          word = peek_word
          if word&.casecmp("PATCH_SCHEMA")&.zero?
            consume_word
            consume_word # the patch id
            skip_trivia
            unless peek_word&.casecmp("TARGET")&.zero?
              raise Error, "PATCH_SCHEMA expects TARGET <schema_id>;"
            end

            consume_word
            result[:target] = consume_word
            consume_semicolon
          elsif word&.casecmp("SCHEMA")&.zero?
            consume_word
            consume_word # the schema id
            consume_semicolon
          end
          until at_end?
            skip_trivia
            break if peek_word&.casecmp("END_PATCH_SCHEMA")&.zero?
            break if peek_word&.casecmp("END_SCHEMA")&.zero?

            result[:items] << parse_item
          end
          result
        end

        private

        def at_end?
          @pos >= source.length
        end

        def skip_trivia
          until at_end?
            match = source[@pos..].match(/\A(?:\s+|\(\*.*?\*\))/m)
            break unless match

            @pos += match[0].length
          end
        end

        def peek_word
          skip_trivia
          (source[@pos..] || "").match(/\A[A-Za-z_][A-Za-z0-9_]*/)&.to_s
        end

        def consume_word
          skip_trivia
          match = source[@pos..].match(/\A[A-Za-z_][A-Za-z0-9_]*/)
          raise Error, "expected an identifier at offset #{@pos}" unless match

          @pos += match[0].length
          match[0]
        end

        def consume_semicolon
          skip_trivia
          raise Error, "expected ';' at offset #{@pos}" unless source[@pos] == ";"

          @pos += 1
        end

        def consume_keyword(word)
          skip_trivia
          match = source[@pos..].match(/\A#{Regexp.escape(word)}/i)
          raise Error, "expected #{word} at offset #{@pos}" unless match

          @pos += match[0].length
        end

        def parse_item
          skip_trivia
          item_start = @pos
          word = consume_word
          upper = word.upcase
          if upper == "DELETE"
            kind = consume_word.upcase
            name = consume_word
            consume_semicolon
            { op: :delete, kind: kind, name: name }
          elsif upper == "RENAME"
            kind = consume_word.upcase
            name = consume_word
            consume_keyword("AS")
            new_name = consume_word
            consume_semicolon
            { op: :rename, kind: kind, name: name, new_name: new_name }
          elsif KINDS.include?(upper)
            chunk = capture_declaration(upper, item_start)
            { op: :declaration, kind: upper, decl: parse_declaration(upper, chunk) }
          else
            raise Error, "unsupported patch item '#{word}'"
          end
        end

        # Capture a declaration chunk from its keyword to its END
        # keyword (or the single terminating ';' for CONSTANT),
        # skipping strings and comments; the chunk keeps its
        # terminator for the wrapper parse.
        def capture_declaration(kind, from)
          @chunk_from = from
          if kind == "CONSTANT"
            capture_to_semicolon(@pos)
          else
            capture_to_keyword(END_KEYWORDS.fetch(kind))
          end
          @chunk_text = source[@chunk_from...@pos]
        end

        def capture_to_semicolon(from)
          cursor = from
          depth = 0
          while cursor < source.length
            ch = source[cursor]
            if ch == "'"
              cursor = skip_string(cursor)
            elsif ch == "(" && source[cursor + 1] == "*"
              cursor = skip_comment(cursor)
            else
              depth += 1 if ch == "("
              depth -= 1 if ch == ")"
              if ch == ";" && depth.zero?
                @pos = cursor + 1
                return
              end

              cursor += 1
            end
          end
          raise Error, "unterminated CONSTANT declaration"
        end

        def capture_to_keyword(terminator)
          pattern = /#{terminator}\s*;/i
          cursor = @pos
          while cursor < source.length
            ch = source[cursor]
            if ch == "'"
              cursor = skip_string(cursor)
            elsif ch == "(" && source[cursor + 1] == "*"
              cursor = skip_comment(cursor)
            elsif (match = source[cursor..].match(/\A#{pattern}/))
              @pos = cursor + match.end(0)
              return
            else
              cursor += 1
            end
          end
          raise Error, "unterminated declaration (expected #{terminator};)"
        end

        def skip_string(from)
          cursor = from + 1
          while cursor < source.length
            return cursor + 1 if source[cursor] == "'" && source[cursor + 1] != "'"

            cursor += source[cursor] == "'" ? 2 : 1
          end
          raise Error, "unterminated string"
        end

        def skip_comment(from)
          cursor = source.index("*)", from + 2)
          raise Error, "unterminated comment" unless cursor

          cursor + 2
        end

        # Parse the captured declaration text by wrapping it in a
        # scratch schema and running the normal parser. A CONSTANT
        # patch body (a lone `CONSTANT id : type := expr;`) closes
        # with END_CONSTANT for the wrapper's grammar.
        def parse_declaration(kind, _chunk)
          suffix = kind == "CONSTANT" ? " END_CONSTANT;" : ""
          wrapper = "SCHEMA __patch_scratch;\n#{@chunk_text}#{suffix}\nEND_SCHEMA;"
          repository = Expressir::Express::Parser.from_exp(wrapper,
                                                           skip_references: true)
          collection = repository.schemas.first.public_send(COLLECTIONS.fetch(kind))
          decl = collection.first
          raise Error, "the #{kind} declaration did not parse" unless decl

          decl
        end
      end
    end
  end
end
