# frozen_string_literal: true

require "spec_helper"
require "json"

RSpec.describe Expressir::Interop::ExpressgSvg do
  let(:schema) do
    Expressir::Express::Parser.from_exp(<<~EXP).schemas.first
      SCHEMA demo;
      TYPE status_select = SELECT (base, person); END_TYPE;
      TYPE color = ENUMERATION OF (red, green); END_TYPE;
      ENTITY base;
        id : STRING;
      END_ENTITY;
      ENTITY person
        SUBTYPE OF (base);
        name : OPTIONAL STRING;
        roles : SET [1:?] OF status_select;
        DERIVE
          age : INTEGER := 21;
        INVERSE
          org : base FOR person;
      END_ENTITY;
      END_SCHEMA;
    EXP
  end

  let(:document) { Expressir::Interop::Expressg.entity_level(schema) }

  def render_or_skip(adapter)
    adapter.render
  rescue Expressir::Interop::Expressg::Renderer::UnavailableError,
         Expressir::Interop::Expressg::Renderer::UnsupportedError => e
    skip "etassia DIM 0.2 renderer not available: #{e.message}"
  end

  describe "DIM 0.2 emission" do
    it "emits the entity-level DIM 0.2 document from a schema" do
      adapter = described_class.from_schema(schema)
      expect(adapter.document).to eq(document)
      expect(adapter.document["dim"]).to eq("0.2")
      expect(adapter.document["title"]).to eq(
        "Complete entity level diagram of demo (Page 1 of 1)",
      )
      expect(Expressir::Interop::Expressg::Dim.errors(adapter.document))
        .to be_empty
    end

    it "maps a schema handed to new into its DIM 0.2 document" do
      expect(described_class.new(schema).document).to eq(document)
    end

    it "accepts a DIM 0.2 document Hash or JSON String" do
      expect(described_class.new(document).document).to eq(document)
      parsed = JSON.parse(JSON.generate(document))
      expect(described_class.new(JSON.generate(document)).document)
        .to eq(parsed)
    end

    it "validates against dim-0.2.schema.json when the schema is present" do
      begin
        require "json_schemer"
      rescue LoadError
        skip "json_schemer not available"
      end
      schema_path = ENV["DIM_0_2_SCHEMA"] || File.expand_path(
        "../../../../../etassia/docs/dim/dim-0.2.schema.json", __dir__
      )
      skip "dim-0.2.schema.json not available" unless File.exist?(schema_path)

      schemer = JSONSchemer.schema(File.read(schema_path))
      errors = schemer.validate(document).to_a
      expect(errors).to be_empty, errors.map { |e| e["error"] }.join("\n")
    end
  end

  describe "retired in-expressir renderer" do
    it "rejects a malformed JSON string" do
      expect { described_class.new("{").render }
        .to raise_error(
          Expressir::Interop::Expressg::Renderer::InvalidDocumentError,
          /not valid JSON/,
        )
    end

    it "refuses a legacy DIM 0.1 document" do
      legacy = Expressir::Express::ExpressgExporter.new(schema).export
      expect(legacy["dim"]).to eq("0.1")

      expect { described_class.new(legacy).render }
        .to raise_error(
          Expressir::Interop::Expressg::Renderer::InvalidDocumentError,
          /renders DIM 0\.2 documents only/,
        )
    end
  end

  describe "etassia rendering (gated on a DIM 0.2 engine)" do
    it "renders the schema through the DIM 0.2 emitter and etassia" do
      svg = render_or_skip(described_class.from_schema(schema))
      expect(svg).to start_with("<svg")
      expect(svg).to include("person")
      expect(svg).to include("Complete entity level diagram of demo")
      expect(svg).not_to include("<marker")
      expect(described_class.render(document)).to eq(svg)
    end
  end
end
