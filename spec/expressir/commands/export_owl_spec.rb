# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Expressir::Commands::ExportOwl do
  let(:dir) { Dir.mktmpdir("owl-cli") }
  let(:exp) { File.join(dir, "s.exp") }
  let(:out) { File.join(dir, "s.ttl") }

  before do
    File.write(exp, <<~EXP)
      SCHEMA s;
      ENTITY base SUBTYPE OF (other);
        code : INTEGER;
      UNIQUE
        UR1 : code;
      WHERE
        WR1 : code > 0;
      END_ENTITY;
      ENTITY other;
      END_ENTITY;
      END_SCHEMA;
    EXP
  end

  after { FileUtils.remove_entry(dir) }

  it "writes the OWL Turtle to the --output path" do
    described_class.new({ output: out }).run(exp)

    document = File.read(out)
    expect(document).to include("@prefix owl: <http://www.w3.org/2002/07/owl#> .")
    expect(document).to include("@prefix express: <https://expressir.org/owl/express#> .")
    expect(document).to include("ex:base a owl:Class")
    expect(document).to include("owl:hasKey ( ex:code )")
    expect(document).to include("ex:base_where_WR1 a express:WhereRule")
    Expressir::OwlGate.parse_and_validate(document)
  end

  it "honours --base-iri and writes to stdout by default" do
    output = capture_stdout do
      Expressir::Cli.start(
        ["export-owl", "--base-iri", "https://example.org/x#", exp],
      )
    end
    expect(output).to include("@prefix ex: <https://example.org/x#> .")
    expect(output).to include("<https://example.org/x#> a owl:Ontology")
    expect(output).to include("ex:base a owl:Class")
  end
end
