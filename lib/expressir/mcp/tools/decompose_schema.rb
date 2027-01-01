# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `decompose_schema`: split one long-form schema into modular
      # short-form schemas linked with USE FROM / REFERENCE FROM.
      class DecomposeSchema < Tool
        define(
          name: "decompose_schema",
          description: "Decompose a long-form EXPRESS schema into modular " \
                       "short-form schemas with USE FROM / REFERENCE FROM " \
                       "interfaces. Without a plan, Annex G.NM.1 clash " \
                       "munging (<schema>_dot_<name>) is recovered under the " \
                       "prefix schema and un-munged; everything else stays in " \
                       "the root schema. plan maps target schema ids to " \
                       "longform declaration names (unlisted declarations go " \
                       "to the root schema). Returns each schema's id, " \
                       "declarations, interfaces and formatted text, plus " \
                       "the combined multi-schema text.",
          schema: {
            "type" => "object",
            "properties" => {
              "source" => { "type" => "string",
                            "description" => "Longform EXPRESS source text (alternative to path)" },
              "path" => { "type" => "string",
                          "description" => "Path to the longform EXPRESS file" },
              "schema" => { "type" => "string",
                            "description" => "Longform schema id to decompose (default: first schema)" },
              "plan" => { "type" => "object",
                          "description" => "Decomposition plan: an object mapping target schema ids " \
                                           "to lists of longform declaration names, or " \
                                           "{ schemas: {...}, root: id, unmunge: bool }" },
              "root_name" => { "type" => "string",
                               "description" => "Root schema id (default: the longform schema id)" },
              "unmunge" => { "type" => "boolean",
                             "description" => "Restore <schema>_dot_<name> declarations to <name>; " \
                                              "default true without a plan, false with one" },
            },
            "anyOf" => [
              { "required" => ["source"] },
              { "required" => ["path"] },
            ],
          },
        )

        private

        def perform(args)
          model = Inputs.schema_model(args, skip_references: true)
          schema = Inputs.select_schema(model, args["schema"])

          plan = args["plan"]
          unless plan.nil? || plan.is_a?(Hash)
            raise ToolError, "plan must be an object mapping schema ids to declaration lists"
          end

          root_name = args["root_name"]
          if !root_name.nil? && !root_name.is_a?(String)
            raise ToolError, "root_name must be a string"
          end

          unmunge = Inputs.bool(args, "unmunge", nil)

          decomposer = Expressir::Express::Decomposer.new(
            schema,
            plan: plan,
            root_name: root_name,
            unmunge: unmunge,
          ).decompose

          {
            "root" => decomposer.root_schema.id,
            "schemas" => decomposer.schemas.map do |item|
              {
                "id" => item.id,
                "declarations" => decomposer.assignments[item.id],
                "interfaces" => decomposer.imports[item.id],
                "text" => Expressir::Express::Formatter.format(item),
              }
            end,
            "interfaces" => decomposer.imports,
            "text" => decomposer.text,
          }
        rescue Expressir::Express::Decomposer::Error => e
          raise ToolError, e.message
        end
      end
    end
  end
end
