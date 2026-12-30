# frozen_string_literal: true

module Expressir
  module Lsp
    # LSP range arithmetic over UTF-16 line/character positions.
    module Ranges
      module_function

      def position(value)
        [value["line"].to_i, value["character"].to_i]
      end

      def compare(left, right)
        position(left) <=> position(right)
      end

      # Whether two ranges overlap (touching endpoints count as overlap,
      # so a zero-length cursor range inside a span intersects it).
      def intersects?(left, right)
        compare(left["start"], right["end"]) <= 0 &&
          compare(right["start"], left["end"]) <= 0
      end

      def within_position?(range, position)
        compare(range["start"], position) <= 0 &&
          compare(position, range["end"]) <= 0
      end
    end
  end
end
