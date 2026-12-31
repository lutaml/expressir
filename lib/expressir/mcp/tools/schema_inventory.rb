# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `schema_inventory`: compact per-schema declaration inventory.
      class SchemaInventory < Tool
        define(
          name: "schema_inventory",
          description: "Return a compact inventory of the schemas in an EXPRESS " \
                       "input: per schema id, version, file, interface clauses " \
                       "(USE/REFERENCE FROM with items and aliases), declaration " \
                       "counts and declaration names for constants, types, " \
                       "entities, subtype constraints, functions, rules and " \
                       "procedures, plus totals.",
          schema: {
            "type" => "object",
            "properties" => {
              "source" => { "type" => "string",
                            "description" => "EXPRESS source text (alternative to path)" },
              "path" => { "type" => "string",
                          "description" => "Path to an EXPRESS file (alternative to source)" },
              "paths" => {
                "type" => "array",
                "items" => { "type" => "string" },
                "description" => "Paths to one or more EXPRESS files parsed as one repository",
              },
            },
            "anyOf" => [
              { "required" => ["source"] },
              { "required" => ["path"] },
              { "required" => ["paths"] },
            ],
          },
        )

        private

        def perform(args)
          Inventory.build(Inputs.schema_model(args))
        end
      end
    end
  end
end
