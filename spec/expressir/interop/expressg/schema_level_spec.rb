# frozen_string_literal: true

require "spec_helper"
require "json"

RSpec.describe Expressir::Interop::Expressg::SchemaLevel do
  def parse_fixture(name)
    path = File.expand_path(
      "../../../fixtures/expressg/#{name}.exp", __dir__
    )
    Expressir::Express::Parser.from_file(path)
  end

  def golden(name)
    path = File.expand_path(
      "../../../fixtures/expressg/golden/#{name}.json", __dir__
    )
    JSON.parse(File.read(path))
  end

  let(:example_one) { parse_fixture("j_example1") }
  let(:example_two) { parse_fixture("j_example2") }

  it "matches the Annex J j-example_one schema-level golden" do
    document = described_class.new(example_one.schemas).export
    expect(document).to eq(golden("example1_schema"))
    expect(Expressir::Interop::Expressg::Dim.errors(document)).to be_empty
  end

  it "emits schema boxes with a header divider and name in the upper half" do
    document = described_class.new(example_one.schemas).export
    expect(document["title"]).to eq(
      "Complete schema level diagram of geom, top (Page 1 of 1)",
    )
    expect(document["graph"]["children"].map { |node| node["id"] }).to eq(
      %w[schema-geom schema-top],
    )
    document["graph"]["children"].each do |node|
      expect(node).to include("shape" => "rect", "divider" => true)
      expect(node["content"].length).to eq(1)
      expect(node["content"].first["role"]).to eq("title")
    end
  end

  it "draws USE as a solid line with an open circle at the used schema " \
     "and lists the item names and renames" do
    document = described_class.new(example_one.schemas).export
    use = document["graph"]["edges"].find { |edge| edge["id"].start_with?("use-") }
    expect(use).to include(
      "sources" => ["schema-top"], "targets" => ["schema-geom"],
      "style" => "association", "line" => "solid",
      "ends" => { "target" => "open-circle" }
    )
    expect(use["labels"].map { |label| label["text"] })
      .to contain_exactly("curve", "point > node")
    expect(use["labels"].map { |label| label["side"] }.uniq).to eq(["above"])
  end

  it "draws REFERENCE as a dashed line with an open circle at the " \
     "referenced schema" do
    document = described_class.new(example_one.schemas).export
    reference = document["graph"]["edges"]
      .find { |edge| edge["id"].start_with?("reference-") }
    expect(reference).to include(
      "sources" => ["schema-top"], "targets" => ["schema-geom"],
      "style" => "reference", "line" => "dashed",
      "ends" => { "target" => "open-circle" }
    )
    expect(reference["labels"].map { |label| label["text"] }).to eq(["surface"])
    expect(reference["labels"].first["side"]).to eq("below")
  end

  it "emits the six schema boxes and eight interface lines of j-example_two" do
    document = described_class.new(example_two.schemas).export
    expect(document).to eq(golden("example2_schema"))
    expect(Expressir::Interop::Expressg::Dim.errors(document)).to be_empty
    expect(document["graph"]["children"].map { |node| node["id"] }).to eq(
      %w[
        schema-stuff schema-whatsits schema-widgets schema-things
        schema-gadgets schema-whosits
      ],
    )
    edges = document["graph"]["edges"]
    expect(edges.length).to eq(8)
    expect(edges.count { |edge| edge["line"] == "solid" }).to eq(3)
    expect(edges.count { |edge| edge["line"] == "dashed" }).to eq(5)
    expect(edges.map { |edge| edge["id"] }).to eq(
      %w[
        reference-whatsits-stuff use-widgets-whosits use-widgets-gadgets
        reference-widgets-things use-gadgets-stuff reference-gadgets-things
        reference-whosits-stuff reference-whosits-whatsits
      ],
    )
    edges.each do |edge|
      expect(edge["labels"]).to eq([])
      expect(edge["ends"]).to eq("target" => "open-circle")
    end
  end

  it "is deterministic" do
    first = described_class.new(example_one.schemas).export_json
    second = described_class.new(example_one.schemas).export_json
    expect(second).to eq(first)
  end

  it "returns an empty interface list for schemas with no interfaces" do
    document = described_class.new(
      example_one.schemas.select { |schema| schema.id == "geom" },
    ).export
    expect(document["graph"]["children"].map { |node| node["id"] })
      .to eq(["schema-geom"])
    expect(document["graph"]["edges"]).to eq([])
  end
end
