# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `type_population`: ISO 10303-11 9.2.5 instance typing — the
      # entities each Part 21 instance conforms to, plus typing issues
      # (unknown keywords, duplicate complex parts, ONEOF violations).
      class TypePopulation < Tool
        define(
          name: "type_population",
          description: "Type every instance of a Part 21 population against " \
                       "the schema (ISO 10303-11 9.2.5): the entities each " \
                       "instance conforms to (including supertypes) and the " \
                       "typing issues (unknown keyword, duplicated complex " \
                       "part, ONEOF exclusivity).",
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
          typing = Expressir::P21::Typing.new(
            schema, short_names: Inputs.short_names(args)
          )
          instances = population.instances.map do |id, record|
            instance_entry(id, record, typing)
          end
          {
            "valid" => instances.all? { |entry| entry["issues"].empty? },
            "instances" => instances,
          }
        end

        def instance_entry(id, record, typing)
          result = typing.result(record)
          keywords = if record.is_a?(Expressir::P21::ComplexRecord)
                       record.records.map(&:keyword)
                     else
                       [record.keyword]
                     end
          {
            "id" => id,
            "keywords" => keywords,
            "entities" => result.entities.map(&:id),
            "issues" => result.issues,
          }
        end
      end
    end
  end
end
