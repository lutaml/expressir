# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `validate_population_semantic`: the population-scale rule engine
      # (entity WHERE rules over subtypes, UNIQUE rules, global RULEs).
      class ValidatePopulationSemantic < Tool
        define(
          name: "validate_population_semantic",
          description: "Evaluate the schema's semantic rules over a Part 21 " \
                       "population: entity WHERE rules (scoped over subtypes), " \
                       "UNIQUE rules and global RULE declarations. Returns a " \
                       "valid flag and the findings with kind, instance, rule " \
                       "id and message (clause citations included).",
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
              "short_names" => {
                "type" => "object",
                "additionalProperties" => { "type" => "string" },
                "description" => "Short-name map: exchange keyword => entity name",
              },
            },
            "allOf" => [
              {
                "anyOf" => [
                  { "required" => ["schema_source"] },
                  { "required" => ["schema_path"] },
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
          schema = Inputs.first_schema(Inputs.schema_model(args, prefix: "schema"))
          population = Inputs.population_model(args)
          findings = Expressir::Eval::Population.check(
            schema, population, short_names: Inputs.short_names(args)
          )
          {
            "valid" => findings.empty?,
            "findings" => findings.map { |finding| serialize_finding(finding) },
          }
        end

        def serialize_finding(finding)
          {
            "kind" => finding.kind.to_s,
            "instance" => finding.instance,
            "rule_id" => finding.rule_id.to_s,
            "message" => finding.message,
          }
        end
      end
    end
  end
end
