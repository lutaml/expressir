# frozen_string_literal: true

require "spec_helper"
require "json"
require "moxml"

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

  let(:dim) { Expressir::Express::ExpressgExporter.new(schema).export }
  let(:svg) { described_class.new(dim).render }
  let(:document) { Moxml::Context.new.parse(svg) }
  let(:root) { document.root }
  let(:node_ids) do
    elements(root, "g").filter_map { |g| attribute(g, "data-node-id") }
  end
  let(:edge_ids) do
    elements(root, "g").filter_map { |g| attribute(g, "data-edge-id") }
  end

  def local_name(node)
    node.name.to_s.split(":").last
  end

  def attribute(node, name)
    pair = node.attributes.find { |a| a.name.to_s.split(":").last == name }
    pair&.value
  end

  def descendants(node)
    node.children.grep(Moxml::Element).flat_map do |child|
      [child, *descendants(child)]
    end
  end

  def elements(node, name)
    descendants(node).select { |child| local_name(child) == name }
  end

  def node_group(id)
    elements(root, "g").find { |g| attribute(g, "data-node-id") == id }
  end

  def labels(id)
    elements(node_group(id), "text").map { |text| text.text.to_s.strip }
  end

  def edge_group(id)
    elements(root, "g").find { |g| attribute(g, "data-edge-id") == id }
  end

  it "renders a well-formed standalone SVG document" do
    expect(local_name(root)).to eq("svg")
    expect(svg).to include('xmlns="http://www.w3.org/2000/svg"')
    width = attribute(root, "width").to_i
    height = attribute(root, "height").to_i
    expect(width).to be > 0
    expect(height).to be > 0
    expect(attribute(root, "viewBox")).to eq("0 0 #{width} #{height}")
  end

  it "draws one box per DIM node and one line per DIM edge" do
    expect(node_ids).to eq(dim["graph"]["children"].map { |n| n["id"] })
    expect(elements(root, "rect").length).to eq(dim["graph"]["children"].length)
    expect(edge_ids).to eq(dim["graph"]["edges"].map { |e| e["id"] })
    expect(elements(root, "line").length).to eq(dim["graph"]["edges"].length)
  end

  it "labels nodes with title, stereotype and member blocks" do
    expect(labels("entity-person")).to contain_exactly(
      "person", "ENTITY", "name?: STRING",
      "roles: SET [1:?] OF status_select",
      "DERIVE age: INTEGER",
      "INVERSE org: base"
    )
    expect(labels("type-status_select")).to contain_exactly(
      "status_select", "SELECT", "base", "person"
    )
    expect(labels("enum-color")).to contain_exactly(
      "color", "ENUMERATION", "red", "green"
    )
  end

  it "marks derived and inverse members" do
    derived = elements(node_group("entity-person"), "text")
      .find { |text| text.text.to_s.strip.start_with?("DERIVE ") }
    inverse = elements(node_group("entity-person"), "text")
      .find { |text| text.text.to_s.strip.start_with?("INVERSE ") }
    expect(attribute(derived, "class")).to include("derived")
    expect(attribute(inverse, "class")).to include("inverse")
  end

  it "styles relation lines with EXPRESS-G markers" do
    generalization = edge_group("subtype-person-0")
    line = elements(generalization, "line").first
    expect(attribute(line, "marker-end"))
      .to eq("url(#marker-generalization)")
    expect(attribute(line, "stroke-dasharray")).to be_nil

    reference = edge_group("inverse-person-org")
    reference_line = elements(reference, "line").first
    expect(attribute(reference_line, "stroke-dasharray")).to eq("6 4")
    expect(attribute(reference_line, "marker-end"))
      .to eq("url(#marker-reference)")
    expect(elements(reference, "text").map { |t| t.text.strip })
      .to eq(["INVERSE org"])

    association = edge_group("select-status_select-base")
    expect(attribute(elements(association, "line").first, "marker-end"))
      .to eq("url(#marker-association)")
  end

  it "separates parallel edges between the same pair of boxes" do
    generalization = elements(edge_group("subtype-person-0"), "line").first
    reference = elements(edge_group("inverse-person-org"), "line").first
    expect(attribute(generalization, "x1")).not_to eq(attribute(reference, "x1"))
    expect(attribute(generalization, "y1")).not_to eq(attribute(reference, "y1"))
  end

  it "defines every edge marker in the defs block" do
    markers = elements(root, "marker").map { |m| attribute(m, "id") }
    expect(markers).to contain_exactly(
      "marker-generalization", "marker-association", "marker-reference",
      "marker-dependency", "marker-composition"
    )
  end

  it "lays supertypes above their subtypes" do
    base = elements(node_group("entity-base"), "rect").first
    person = elements(node_group("entity-person"), "rect").first
    expect(attribute(base, "y").to_f).to be < attribute(person, "y").to_f
  end

  it "honours explicit node positions in the DIM document" do
    positioned = JSON.parse(JSON.generate(dim))
    positioned["graph"]["children"].each_with_index do |node, index|
      node["x"] = 40 + (index * 260)
      node["y"] = 80
    end
    rendered = described_class.new(positioned).render
    parsed = Moxml::Context.new.parse(rendered).root
    first = elements(parsed, "g")
      .find { |g| attribute(g, "data-node-id") == "entity-base" }
    rect = elements(first, "rect").first
    expect(attribute(rect, "x").to_f).to eq(40.0)
    expect(attribute(rect, "y").to_f).to eq(80.0)
  end

  it "skips edges whose endpoints are not nodes in the graph" do
    dangling = JSON.parse(JSON.generate(dim))
    dangling["graph"]["edges"] << {
      "id" => "dangling", "sources" => ["entity-base"],
      "targets" => ["entity-missing"], "style" => "association"
    }
    rendered = described_class.new(dangling).render
    parsed = Moxml::Context.new.parse(rendered).root
    ids = elements(parsed, "g").filter_map do |g|
      attribute(g, "data-edge-id")
    end
    expect(ids).not_to include("dangling")
    expect(elements(parsed, "line").length).to eq(dim["graph"]["edges"].length)
  end

  it "renders a schema straight through from_schema" do
    expect(described_class.from_schema(schema).render).to eq(svg)
    expect(described_class.render(dim)).to eq(svg)
  end

  it "accepts a DIM JSON string" do
    expect(described_class.new(JSON.generate(dim)).render).to eq(svg)
  end

  if ENV["EXPRESSIR_CONFORMANCE"]
    it "renders every schema in the stepmod resource slice" do
      stepmod = ENV["STEPMOD_DIR"] ||
        File.expand_path("~/src/mn/iso-10303-stepmod")
      corpus = File.join(stepmod, "data/resources")
      skip "stepmod corpus not present at #{corpus}" unless Dir.exist?(corpus)

      files = Dir[File.join(corpus, "**/*.exp")]
        .select { |file| File.size(file) < 250_000 }
      rendered = 0
      files.each do |path|
        repository = Expressir::Express::Parser.from_file(path)
        Array(repository.schemas).each do |item|
          svg = described_class.from_schema(item).render
          expect(svg).to include("<svg")
          rendered += 1
        end
      rescue Parsanol::ParseFailed, Expressir::Express::Error::SchemaParseFailure
        next
      end
      expect(rendered).to be > 200
    end
  end
end
