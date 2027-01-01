# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `patch`: apply an eengine-style PATCH_SCHEMA to a base schema.
      class Patch < Tool
        define(
          name: "patch",
          description: "Apply an eengine-style patch schema (DELETE / RENAME / " \
                       "replace-or-add declarations; RENAME also rewrites the " \
                       "scoped references to the renamed declaration) to a " \
                       "base EXPRESS schema and return the patched schema " \
                       "formatted as EXPRESS.",
          schema: {
            "type" => "object",
            "properties" => {
              "base_source" => { "type" => "string",
                                 "description" => "Base EXPRESS source text" },
              "base_path" => { "type" => "string",
                               "description" => "Path to the base EXPRESS file" },
              "patch" => { "type" => "string",
                           "description" => "PATCH_SCHEMA text to apply" },
              "patch_path" => { "type" => "string",
                                "description" => "Path to a patch schema file" },
              "source" => { "type" => "string",
                            "description" => "Alias for base_source" },
              "path" => { "type" => "string",
                          "description" => "Alias for base_path" },
            },
            "allOf" => [
              {
                "anyOf" => [
                  { "required" => ["base_source"] },
                  { "required" => ["base_path"] },
                  { "required" => ["source"] },
                  { "required" => ["path"] },
                ],
              },
              {
                "anyOf" => [
                  { "required" => ["patch"] },
                  { "required" => ["patch_path"] },
                ],
              },
            ],
          },
        )

        private

        def perform(args)
          model = Inputs.schema_model(args, prefix: "base", skip_references: true)
          patch_text = Inputs.text_or_file(args, "patch")
          schema = begin
            Expressir::Express::PatchSchema.apply(model, patch_text)
          rescue Expressir::Express::PatchSchema::Error => e
            raise ToolError, "patch failed: #{e.message}"
          end
          text = Expressir::Express::PrettyFormatter.new.format(model)
          { "schema" => schema.id, "text" => text }
        end
      end
    end
  end
end
