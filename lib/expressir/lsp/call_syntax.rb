# frozen_string_literal: true

module Expressir
  module Lsp
    # Lexical call-site helpers over the masked document text: locate
    # `identifier (` call sites, their argument spans, and the callee
    # before an opening parenthesis. Comments and string literals are
    # blanked out so their punctuation never reads as syntax.
    module CallSyntax
      DECLARATION_KEYWORDS = %w[FUNCTION PROCEDURE ENTITY TYPE RULE].freeze
      WHITESPACE_BYTES = [32, 9, 10, 13].freeze

      module_function

      def masked(document)
        SourceScanner.new(document.text).masked_text
      end

      # Every `identifier (` call site in source order:
      # { name:, byte:, open: } for the identifier start and its opening
      # parenthesis. Keywords and declaration heads are skipped.
      def scan_calls(masked)
        calls = []
        index = 0
        size = masked.bytesize
        while index < size
          unless identifier_start?(masked.getbyte(index))
            index += 1
            next
          end

          start = index
          index += 1 while index < size && identifier_part?(masked.getbyte(index))
          word = utf8(masked.byteslice(start, index - start).to_s)
          next if declaration_name?(masked, start)
          next if Syntax.keyword?(word) &&
            !Syntax::BUILTIN_FUNCTIONS.include?(word.upcase)

          open = opening_paren_after(masked, index)
          calls << { name: word, byte: start, open: open } if open
        end
        calls
      end

      # The first non-whitespace byte after `(` or a top-level comma for
      # each argument of the parenthesized list opening at `open`.
      def argument_starts(masked, open)
        bounds = argument_bounds(masked, open)
        bounds.filter_map(&:first)
      end

      def argument_bounds(masked, open)
        bounds = []
        depth = 0
        start = nil
        index = open + 1
        size = masked.bytesize
        while index < size
          byte = masked.getbyte(index)
          case byte
          when 40, 91 then depth += 1
          when 41
            if depth.zero?
              bounds << [start, index] if start
              break
            end
            depth -= 1
          when 93 then depth -= 1 if depth.positive?
          when 44
            if depth.zero?
              bounds << [start, index] if start
              start = nil
            end
          else
            start = index if start.nil? && !whitespace_byte?(byte)
          end
          index += 1
        end
        bounds
      end

      def opening_paren_after(masked, from)
        cursor = from
        cursor += 1 while cursor < masked.bytesize && whitespace_byte?(masked.getbyte(cursor))
        masked.getbyte(cursor) == 40 ? cursor : nil
      end

      # The opening parenthesis enclosing `byte`, scanning backwards
      # over balanced parentheses and stopping at a statement boundary.
      def opening_paren_before(masked, byte)
        depth = 0
        index = byte - 1
        while index >= 0
          case masked.getbyte(index)
          when 41 then depth += 1
          when 40
            return index if depth.zero?

            depth -= 1
          when 59 then return nil if depth.zero?
          end
          index -= 1
        end
        nil
      end

      # The identifier immediately before the opening parenthesis.
      def callee_before(masked, open)
        index = open - 1
        index -= 1 while index >= 0 && whitespace_byte?(masked.getbyte(index))
        finish = index
        index -= 1 while index >= 0 && identifier_byte?(masked.getbyte(index))
        start = index + 1
        return nil if start > finish

        word = utf8(masked.byteslice(start, finish - start + 1).to_s)
        return nil unless word.match?(/\A[A-Za-z]/)
        return nil if declaration_name?(masked, start)

        { text: word, byte: start }
      end

      def declaration_name?(masked, start)
        index = start - 1
        index -= 1 while index >= 0 && whitespace_byte?(masked.getbyte(index))
        finish = index
        index -= 1 while index >= 0 && identifier_byte?(masked.getbyte(index))
        return false if index + 1 > finish

        word = utf8(masked.byteslice(index + 1, finish - index).to_s).upcase
        DECLARATION_KEYWORDS.include?(word)
      end

      def identifier_start?(byte)
        return false unless byte

        byte.between?(65, 90) || byte.between?(97, 122) || byte == 95
      end

      def identifier_part?(byte)
        identifier_start?(byte) ||
          (byte.is_a?(Integer) && byte.between?(48, 57))
      end

      def identifier_byte?(byte)
        identifier_part?(byte)
      end

      def whitespace_byte?(byte)
        WHITESPACE_BYTES.include?(byte)
      end

      def utf8(text)
        text.dup.force_encoding(Encoding::UTF_8)
      end
    end
  end
end
