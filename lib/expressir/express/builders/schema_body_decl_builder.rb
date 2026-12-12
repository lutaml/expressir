# frozen_string_literal: true

module Expressir
  module Express
    module Builders
      # Builds schema_body_declaration nodes - dispatches to declaration or rule.
      class SchemaBodyDeclBuilder
        def call(ast_data)
          if ast_data[:declaration]
            Builder.build({ declaration: ast_data[:declaration] })
          elsif ast_data[:rule_decl]
            Builder.build({ rule_decl: ast_data[:rule_decl] })
          elsif ast_data[:constant_decl]
            # ISO 10303-11 §5.1: the schema body's declarations come in
            # any order, so a CONSTANT block rides the body item list
            # wherever it sits (#847); the schema builder sorts it into
            # the constants collection.
            Builder.build({ constant_decl: ast_data[:constant_decl] })
          end
        end
      end
    end
  end
end
