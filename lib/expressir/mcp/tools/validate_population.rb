# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `validate_population`: ISO 10303-21 clause 12 exchange-structure
      # validation of a Part 21 population against a schema.
      class ValidatePopulation < Tool
        define(
          name: "validate_population",
          description: "Validate a Part 21 population against an EXPRESS schema " \
                       "with the ISO 10303-21 clause 12 exchange-structure " \
                       "validator: entity keywords, attribute slots, types, " \
                       "bounds, references and domain rules. Returns a valid " \
                       "flag plus error, warning and full notes lists.",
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
                "description" => "Part 21 JSON interchange value (P21::Json.to_value shape) or its JSON string",
              },
              "short_names" => {
                "type" => "object",
                "additionalProperties" => { "type" => "string" },
                "description" => "Short-name map: exchange keyword => entity name (ISO 10303-21 12.3)",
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
          notes = Expressir::P21::Validator.validate(
            population, schema, short_names: Inputs.short_names(args)
          )
          valid = Expressir::P21::Validator.valid?(notes)
          serialized = notes.map { |note| serialize_note(note) }
          {
            "valid" => valid,
            "errors" => serialized.select { |note| note["severity"] == "error" },
            "warnings" => serialized.select { |note| note["severity"] == "warning" },
            "notes" => serialized,
          }
        end

        def serialize_note(note)
          {
            "id" => note.id.to_s,
            "severity" => note.severity.to_s,
            "instance" => note.instance,
            "message" => note.message,
          }
        end
      end
    end
  end
end
