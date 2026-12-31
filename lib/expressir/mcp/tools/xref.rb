# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `xref`: the eengine-style cross-reference report over a schema
      # and a Part 21 population.
      class Xref < Tool
        define(
          name: "xref",
          description: "Render the eengine-style per-instance cross-reference " \
                       "report for an EXPRESS schema and a Part 21 population: " \
                       "each instance's attributes and the instances that " \
                       "reference it. Uses the native core engine when available " \
                       "and a Ruby port otherwise; the engine field names the lane.",
          schema: {
            "type" => "object",
            "properties" => {
              "schema_source" => { "type" => "string",
                                   "description" => "EXPRESS schema source text" },
              "schema_path" => { "type" => "string",
                                 "description" => "Path to a schema file" },
              "population_source" => { "type" => "string",
                                       "description" => "Part 21 exchange-structure text" },
              "population_path" => { "type" => "string",
                                     "description" => "Path to a Part 21 file" },
              "population" => {
                "type" => %w[object string],
                "description" => "Part 21 JSON interchange value or its JSON string",
              },
              "source" => { "type" => "string",
                            "description" => "Alias for schema_source" },
              "path" => { "type" => "string",
                          "description" => "Alias for schema_path" },
            },
            "allOf" => [
              {
                "anyOf" => [
                  { "required" => ["schema_source"] },
                  { "required" => ["schema_path"] },
                  { "required" => ["source"] },
                  { "required" => ["path"] },
                ],
              },
              {
                "anyOf" => [
                  { "required" => ["population_source"] },
                  { "required" => ["population_path"] },
                  { "required" => ["population"] },
                ],
              },
            ],
          },
        )

        private

        def perform(args)
          schema_source = Inputs.schema_source(args, prefix: "schema")
          population_source = Inputs.population_text(args)
          report, engine = Expressir::Mcp::Xref.report(schema_source, population_source)
          { "format" => "eengine-xref", "engine" => engine, "report" => report }
        rescue Expressir::Mcp::ToolError
          raise
        rescue StandardError => e
          raise ToolError, "xref failed: #{e.message}"
        end
      end
    end
  end
end
