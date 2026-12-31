# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `parse_schema`: parse EXPRESS from source, a path or a list of
      # paths into a compact schema inventory (default) or the full
      # model wire (lutaml hash shape).
      class ParseSchema < Tool
        define(
          name: "parse_schema",
          description: "Parse an EXPRESS schema from source, a file path or a list " \
                       "of paths and return either a compact schema inventory " \
                       "(default: schema ids, versions, files, interface clauses, " \
                       "declaration counts and names) or the full model wire " \
                       "(lutaml hash shape). Parse failures return a tool error.",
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
              "format" => {
                "type" => "string",
                "enum" => %w[inventory wire],
                "default" => "inventory",
                "description" => "inventory: compact declaration inventory; wire: model-hash JSON",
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
          model = Inputs.schema_model(args)
          format = args["format"] || "inventory"
          case format
          when "inventory"
            { "format" => "inventory" }.merge(Inventory.build(model))
          when "wire"
            {
              "format" => "wire",
              "schemas" => Inputs.model_schemas(model).map(&:id),
              "wire" => model.to_hash,
            }
          else
            raise ToolError, "unknown format #{format.inspect} (expected inventory or wire)"
          end
        end
      end
    end
  end
end
