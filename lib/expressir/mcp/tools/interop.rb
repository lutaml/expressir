# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `interop`: render a schema to JSON Schema, OWL/Turtle, SHACL,
      # JSON-LD context, XSD, EXPRESS-G SVG or UML/XMI.
      class Interop < Tool
        FORMATS = %w[json_schema owl shacl jsonld xsd expressg xmi].freeze

        define(
          name: "interop",
          description: "Render the first EXPRESS schema of an input to another " \
                       "notation: json_schema (JSON Schema 2020-12 object), owl " \
                       "(OWL 2 / Turtle, optional base_iri), shacl (W3C SHACL 1.0 " \
                       "shapes graph Turtle, optional base_iri), jsonld (JSON-LD " \
                       "@context object, optional base_iri), xsd (XML Schema " \
                       "text), expressg (EXPRESS-G SVG text) or xmi (UML 2.5.1 " \
                       "/ XMI 2.5.1 text).",
          schema: {
            "type" => "object",
            "properties" => {
              "source" => { "type" => "string",
                            "description" => "EXPRESS source text (alternative to path)" },
              "path" => { "type" => "string",
                          "description" => "Path to an EXPRESS file (alternative to source)" },
              "format" => {
                "type" => "string",
                "enum" => FORMATS,
                "description" => "Target notation",
              },
              "schema" => { "type" => "string",
                            "description" => "Schema id to render when the input declares several" },
              "base_iri" => { "type" => "string",
                              "description" => "OWL ontology IRI base (owl format only)" },
            },
            "anyOf" => [
              { "required" => ["source"] },
              { "required" => ["path"] },
            ],
            "required" => ["format"],
          },
        )

        private

        def perform(args)
          format = args["format"]
          unless FORMATS.include?(format)
            raise ToolError, "format must be one of: #{FORMATS.join(', ')}"
          end

          model = Inputs.schema_model(args)
          schema = Inputs.select_schema(model, args["schema"])
          document = render(format, schema, args["base_iri"])
          { "format" => format, "schema" => schema.id, "document" => document }
        end

        def render(format, schema, base_iri)
          case format
          when "json_schema"
            Expressir::Interop::JsonSchema.new(schema).export
          when "owl"
            Expressir::Interop::Owl.export(schema, base_iri: base_iri)
          when "shacl"
            Expressir::Interop::Shacl.export(schema, base_iri: base_iri)
          when "jsonld"
            Expressir::Interop::JsonLd.new(schema, base_iri: base_iri).document
          when "xsd"
            Expressir::Express::Xsd.format(schema)
          when "expressg"
            Expressir::Interop::ExpressgSvg.from_schema(schema).render
          when "xmi"
            Expressir::Interop::UmlXmi.new(schema).export
          end
        end
      end
    end
  end
end
