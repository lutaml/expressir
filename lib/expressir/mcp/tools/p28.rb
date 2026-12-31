# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `p28`: ISO 10303-28 binding faces — XSD derivation, clause 9 uos
      # emit and parse, and iso_10303_28 document parse.
      class P28 < Tool
        OPERATIONS = %w[xsd uos_emit uos_parse document_parse].freeze

        define(
          name: "p28",
          description: "ISO 10303-28 XML binding tools. operation selects: xsd " \
                       "(derive the clause 7/8/10 XML Schema for a schema, " \
                       "optional configuration XML, inline_base), uos_emit " \
                       "(clause 9 uos XML for a schema + Part 21 population), " \
                       "uos_parse (read a clause 9 uos XML back to Part 21 and " \
                       "the population JSON interchange) or document_parse " \
                       "(parse an iso_10303_28 document: embedded express " \
                       "schemas, uos populations and configurations).",
          schema: {
            "type" => "object",
            "properties" => {
              "operation" => {
                "type" => "string",
                "enum" => OPERATIONS,
                "description" => "P28 operation",
              },
              "schema_source" => { "type" => "string",
                                   "description" => "EXPRESS schema source text" },
              "schema_path" => { "type" => "string",
                                 "description" => "Path to an EXPRESS schema file" },
              "source" => { "type" => "string",
                            "description" => "Alias for schema_source" },
              "path" => { "type" => "string",
                          "description" => "Alias for schema_path" },
              "population_source" => { "type" => "string",
                                       "description" => "Part 21 exchange-structure text (uos_emit)" },
              "population_path" => { "type" => "string",
                                     "description" => "Path to a Part 21 file (uos_emit)" },
              "population" => {
                "type" => %w[object string],
                "description" => "Part 21 JSON interchange value or its JSON string (uos_emit)",
              },
              "xml" => { "type" => "string",
                         "description" => "XML text (uos_parse or document_parse)" },
              "xml_path" => { "type" => "string",
                              "description" => "Path to the XML file (uos_parse or document_parse)" },
              "configuration" => { "type" => "string",
                                   "description" => "Clause 10 configuration XML text" },
              "configuration_path" => { "type" => "string",
                                        "description" => "Path to a clause 10 configuration XML file" },
              "inline_base" => { "type" => "boolean", "default" => false,
                                 "description" => "xsd: inline the Base XML Schema components" },
              "id" => { "type" => "string", "default" => "uos01",
                        "description" => "uos id attribute (uos_emit)" },
              "schema_ref" => { "type" => "string",
                                "description" => "express id referenced by the uos (9.2.6.2)" },
              "target_namespace" => { "type" => "string",
                                      "description" => "Target namespace URI" },
              "prefix" => { "type" => "string",
                            "description" => "Target-namespace prefix" },
              "configuration_ref" => { "type" => "string",
                                       "description" => "uos configuration attribute (9.2.6.1)" },
            },
            "required" => ["operation"],
          },
        )

        private

        def perform(args)
          case args["operation"]
          when "xsd" then xsd(args)
          when "uos_emit" then uos_emit(args)
          when "uos_parse" then uos_parse(args)
          when "document_parse" then document_parse(args)
          else
            raise ToolError,
                  "operation must be one of: #{OPERATIONS.join(', ')}"
          end
        end

        def xsd(args)
          schema = schema_for(args)
          configuration = Inputs.configuration(args)
          options = { inline_base: Inputs.bool(args, "inline_base", false) }
          options[:configuration] = configuration if configuration
          options[:target_namespace] = args["target_namespace"] if args["target_namespace"].is_a?(String)
          options[:prefix] = args["prefix"] if args["prefix"].is_a?(String)
          xml = Expressir::P28::Xsd.format(schema, **options)
          { "operation" => "xsd", "schema" => schema.id, "xml" => xml }
        end

        def uos_emit(args)
          schema = schema_for(args)
          population = Inputs.population_model(args)
          options = { id: args["id"].is_a?(String) ? args["id"] : "uos01" }
          options[:schema_ref] = args["schema_ref"] if args["schema_ref"].is_a?(String)
          options[:target_namespace] = args["target_namespace"] if args["target_namespace"].is_a?(String)
          options[:prefix] = args["prefix"] if args["prefix"].is_a?(String)
          options[:configuration_ref] = args["configuration_ref"] if args["configuration_ref"].is_a?(String)
          configuration = Inputs.configuration(args)
          options[:configuration] = configuration if configuration
          xml = Expressir::P28::Uos.emit(population, schema, **options)
          { "operation" => "uos_emit", "schema" => schema.id, "xml" => xml }
        end

        def uos_parse(args)
          schema = schema_for(args)
          xml = Inputs.text_or_file(args, "xml")
          configuration = Inputs.configuration(args)
          options = configuration ? { configuration: configuration } : {}
          population = Expressir::P28::Uos.parse(xml, schema, **options)
          with_header = population_with_header(population, schema)
          {
            "operation" => "uos_parse",
            "schema" => schema.id,
            "population" => Expressir::P21::Json.to_value(population),
            "p21" => Expressir::P21::Writer.emit(with_header),
          }
        end

        def document_parse(args)
          xml = Inputs.text_or_file(args, "xml")
          parsed = Expressir::P28::Document.parse(xml)
          {
            "operation" => "document_parse",
            "express" => parsed[:express].map do |element|
              {
                "id" => element.id,
                "schema_name" => element.schema_name,
                "source_length" => element.source.to_s.bytesize,
              }
            end,
            "schemas" => parsed[:schemas].keys,
            "units" => parsed[:units].to_h do |id, population|
              [id, Expressir::P21::Json.to_value(population)]
            end,
            "configurations" => parsed[:configurations].keys,
          }
        end

        def schema_for(args)
          Inputs.first_schema(Inputs.schema_model(args, prefix: "schema"))
        end

        # The uos faces carry instances only; a Part 21 file needs a
        # header for the P21 parser (FILE_NAME and FILE_SCHEMA).
        def population_with_header(population, schema)
          return population unless population.header.empty?

          header = {
            "FILE_NAME" => [
              "expressir.p21", "1970-01-01T00:00:00", [""], [""], "", "", ""
            ],
            "FILE_SCHEMA" => [[schema.id.to_s.upcase]],
          }
          Expressir::P21::Population.new(
            header: header, instances: population.instances,
            sections: population.sections, anchors: population.anchors,
            references: population.references
          )
        end
      end
    end
  end
end
