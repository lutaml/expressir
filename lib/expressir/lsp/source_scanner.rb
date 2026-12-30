# frozen_string_literal: true

module Expressir
  module Lsp
    # Lexical scan of EXPRESS source: comment, string and word spans with
    # byte offsets. Shared by semantic tokens and folding ranges.
    class SourceScanner
      Span = Struct.new(:kind, :start_byte, :end_byte, :text,
                        keyword_init: true)
      QUOTES = [39, 34].freeze
      MASKED_KINDS = %i[line_comment block_comment string].freeze

      def initialize(text)
        @text = text.to_s
        @bytes = @text.b
      end

      def spans
        @spans ||= scan
      end

      # A same-length copy of the source with comments and string
      # literals blanked to spaces: byte offsets stay identical while
      # their punctuation never reads as syntax.
      def masked_text
        @masked_text ||= begin
          bytes = @bytes.dup
          spans.each do |span|
            next unless MASKED_KINDS.include?(span.kind)

            (span.start_byte...span.end_byte).each { |index| bytes.setbyte(index, 32) }
          end
          bytes
        end
      end

      private

      def scan
        spans = []
        index = 0
        size = @bytes.bytesize
        while index < size
          byte = @bytes.getbyte(index)
          if pair_at(index) == "--"
            finish = @bytes.index("\n", index) || size
            spans << span(:line_comment, index, finish)
            index = finish
          elsif pair_at(index) == "(*"
            finish = block_comment_end(index, size)
            spans << span(:block_comment, index, finish)
            index = finish
          elsif QUOTES.include?(byte)
            finish = string_end(index, size, byte)
            spans << span(:string, index, finish)
            index = finish
          elsif identifier_start?(byte)
            finish = index + 1
            finish += 1 while finish < size &&
                identifier_part?(@bytes.getbyte(finish))
            spans << span(:word, index, finish)
            index = finish
          else
            index += 1
          end
        end
        spans
      end

      def pair_at(index)
        @bytes.byteslice(index, 2)
      end

      def block_comment_end(start_byte, size)
        depth = 0
        index = start_byte
        while index < size
          pair = pair_at(index)
          if pair == "(*"
            depth += 1
            index += 2
          elsif pair == "*)"
            depth -= 1
            index += 2
            return index if depth.zero?
          else
            index += 1
          end
        end
        size
      end

      def string_end(start_byte, size, quote)
        index = start_byte + 1
        while index < size
          if @bytes.getbyte(index) == quote
            if @bytes.getbyte(index + 1) == quote
              index += 2
            else
              return index + 1
            end
          else
            index += 1
          end
        end
        size
      end

      def identifier_start?(byte)
        return false unless byte

        byte.between?(65, 90) || byte.between?(97, 122) || byte == 95
      end

      def identifier_part?(byte)
        identifier_start?(byte) || byte.between?(48, 57)
      end

      def span(kind, start_byte, end_byte)
        Span.new(kind: kind, start_byte: start_byte, end_byte: end_byte,
                 text: @text.byteslice(start_byte, end_byte - start_byte).to_s)
      end
    end
  end
end
