# frozen_string_literal: true

module Expressir
  module Lsp
    # Shared EXPRESS lexical vocabulary for LSP features: the ISO 10303-11
    # keyword set and Annex B builtin names, partitioned by kind.
    module Syntax
      KEYWORDS = Expressir::Express::Grammar::Parser::KEYWORDS.map(&:to_s).freeze
      KEYWORD_SET = KEYWORDS.to_h { |keyword| [keyword, true] }.freeze

      BUILTIN_TYPES = %w[
        AGGREGATE ARRAY BAG BINARY BOOLEAN GENERIC GENERIC_ENTITY INTEGER
        LIST LOGICAL NUMBER REAL SET STRING
      ].freeze
      BUILTIN_CONSTANTS = %w[TRUE FALSE UNKNOWN SELF CONST_E PI].freeze
      BUILTIN_FUNCTIONS = (
        Expressir::Express::Checker::BUILTINS -
          BUILTIN_TYPES.map(&:downcase) -
          BUILTIN_CONSTANTS.map(&:downcase)
      ).map(&:upcase).freeze

      module_function

      def keyword?(word)
        KEYWORD_SET.key?(word.to_s.upcase)
      end
    end
  end
end
