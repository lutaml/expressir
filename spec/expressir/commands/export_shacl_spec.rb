# frozen_string_literal: true

require "spec_helper"
require "json"
require "tmpdir"

RSpec.describe Expressir::Commands::ExportShacl do
  let(:dir) { Dir.mktmpdir("shacl-cli") }
  let(:exp) { File.join(dir, "s.exp") }
  let(:out) { File.join(dir, "s.ttl") }

  before do
    File.write(exp, <<~EXP)
      SCHEMA s;
      TYPE colour = ENUMERATION OF (red, green);
      END_TYPE;
      ENTITY e;
        name : STRING;
        tone : OPTIONAL colour;
      END_ENTITY;
      END_SCHEMA;
    EXP
  end

  after { FileUtils.remove_entry(dir) }

  it "writes the SHACL shapes Turtle to the --output path" do
    described_class.new({ output: out }).run(exp)

    document = File.read(out)
    expect(document).to include("@prefix sh: <http://www.w3.org/ns/shacl#> .")
    expect(document).to include("ex:eShape a sh:NodeShape")
    expect(document).to include("sh:targetClass ex:e")
    expect(document).to include("sh:in ( \"red\" \"green\" )")
  end

  it "writes the JSON-LD shapes serialization and the context document" do
    jsonld_path = File.join(dir, "s.shapes.jsonld")
    context_path = File.join(dir, "s.context.jsonld")
    described_class.new({ output: jsonld_path, format: "jsonld" }).run(exp)
    described_class.new({ output: context_path, format: "context" }).run(exp)

    shapes = JSON.parse(File.read(jsonld_path))
    context = JSON.parse(File.read(context_path))
    aggregate_failures do
      expect(shapes.dig("@context", "sh")).to eq("http://www.w3.org/ns/shacl#")
      expect(shapes["@graph"].first["@type"]).to eq("sh:NodeShape")
      expect(context.dig("@context", "@vocab"))
        .to eq("https://expressir.org/owl/s#")
      expect(context.dig("@context", "e")).to eq("ex:e")
      expect(context.dig("@context", "name")).to eq("ex:name")
      expect(context.dig("@context", "colour")).to eq("ex:colour")
      expect(context.dig("@context", "red")).to eq("ex:red")
    end
  end

  it "honours --base-iri and the --format default" do
    output = capture_stdout do
      Expressir::Cli.start(
        ["export-shacl", "--base-iri", "https://example.org/x#", exp],
      )
    end
    expect(output).to include("@prefix ex: <https://example.org/x#> .")
    expect(output).to include("sh:targetClass ex:e")
  end

  it "rejects an unknown format" do
    expect do
      described_class.new({ format: "rdfxml" }).run(exp)
    end.to raise_error(Thor::Error, /unsupported format 'rdfxml'/)
  end
end
