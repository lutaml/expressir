# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `compare`: structural diff of two schemas via SchemaCompare and
      # ChangeClassification, optionally deriving a PATCH_SCHEMA.
      class Compare < Tool
        define(
          name: "compare",
          description: "Compare the first schema of a base EXPRESS input with " \
                       "the first schema of a revised input (SchemaCompare " \
                       "collection and attribute deltas with change " \
                       "classification). Returns per-delta op, path and " \
                       "classification; set patch=true to also return the " \
                       "derived PATCH_SCHEMA text.",
          schema: {
            "type" => "object",
            "properties" => {
              "base_source" => { "type" => "string",
                                 "description" => "Base EXPRESS source text" },
              "base_path" => { "type" => "string",
                               "description" => "Path to the base EXPRESS file" },
              "revised_source" => { "type" => "string",
                                    "description" => "Revised EXPRESS source text" },
              "revised_path" => { "type" => "string",
                                  "description" => "Path to the revised EXPRESS file" },
              "patch" => { "type" => "boolean", "default" => false,
                           "description" => "Also derive the PATCH_SCHEMA text from the diff" },
            },
            "allOf" => [
              {
                "anyOf" => [
                  { "required" => ["base_source"] },
                  { "required" => ["base_path"] },
                ],
              },
              {
                "anyOf" => [
                  { "required" => ["revised_source"] },
                  { "required" => ["revised_path"] },
                ],
              },
            ],
          },
        )

        private

        def perform(args)
          base_model = Inputs.schema_model(args, prefix: "base")
          revised_model = Inputs.schema_model(args, prefix: "revised")
          base_schema = Inputs.first_schema(base_model)
          revised_schema = Inputs.first_schema(revised_model)
          deltas = Expressir::Express::SchemaCompare.compare(
            base_schema, revised_schema
          )
          Expressir::Express::ChangeClassification.apply(deltas, base_schema)
          counts = { "added" => 0, "removed" => 0, "changed" => 0 }
          serialized = deltas.map do |delta|
            counts[delta.op.to_s] = counts.fetch(delta.op.to_s, 0) + 1
            {
              "op" => delta.op.to_s,
              "path" => delta.path,
              "classification" => delta.classification&.value,
            }
          end
          result = {
            "base" => base_schema.id,
            "revised" => revised_schema.id,
            "counts" => counts,
            "deltas" => serialized,
          }
          if Inputs.bool(args, "patch", false)
            result["patch"] = Expressir::Commands::Compare.new({})
              .generate_patch(base_model, revised_model)
          end
          result
        end
      end
    end
  end
end
