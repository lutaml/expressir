# frozen_string_literal: true

require "spec_helper"

RSpec.describe Expressir::Interop::Expressg::Dim do
  let(:document) do
    described_class.document(
      graph_id: "schema-demo",
      children: [
        described_class.node(
          id: "entity-person",
          content: [described_class.label("person", "title")],
        ),
        described_class.node(
          id: "simple-STRING",
          content: [described_class.label("STRING", "title")],
          bars: "right",
        ),
      ],
      edges: [
        described_class.edge(
          id: "attr-name",
          sources: ["entity-person"],
          targets: ["simple-STRING"],
          ends: { "target" => "open-circle" },
          labels: [{ "text" => "name", "placement" => "source",
                     "side" => "above" }],
        ),
      ],
    )
  end

  it "builds a valid DIM 0.2 document" do
    expect(described_class.errors(document)).to eq([])
    expect(described_class.valid?(document)).to be(true)
    expect(document["dim"]).to eq("0.2")
    expect(document["graph"]["layoutOptions"]).to eq(
      "elk.algorithm" => "layered",
      "elk.direction" => "RIGHT",
      "elk.spacing.nodeNode" => "48",
      "elk.layered.spacing.nodeNodeBetweenLayers" => "120",
    )
    expect(document["graph"]["edges"].first["layoutOptions"]).to eq(
      "edge.routing" => "orthogonal",
    )
  end

  it "sizes nodes from their content" do
    short = described_class.node(id: "short",
                                 content: [described_class.label("a")])
    expect(short).to include("width" => 100, "height" => 40)
    wide = described_class.node(
      id: "wide",
      content: [described_class.label("support_resource_schema.identifier")],
    )
    expect(wide["width"]).to eq(24 + (8 * 34))
    expect(wide["height"]).to eq(40)
    tall = described_class.node(
      id: "tall",
      content: [described_class.label("(ABS)"), described_class.label("name")],
    )
    expect(tall["height"]).to eq(60)
  end

  it "grows nodes to give every relationship line its own port row" do
    expect(described_class.port_height(1)).to eq(40)
    expect(described_class.port_height(2)).to eq(56)
    expect(described_class.port_height(6)).to eq(136)
    children = [
      described_class.node(id: "a", content: [described_class.label("a")]),
      described_class.node(id: "b", content: [described_class.label("b")]),
      described_class.node(id: "c", content: [described_class.label("c")]),
      described_class.node(id: "d", content: [described_class.label("d")]),
    ]
    edges = [
      described_class.edge(id: "e1", sources: ["a"], targets: ["b"],
                           line: "thick"),
      described_class.edge(id: "e2", sources: ["a"], targets: ["c"],
                           line: "thick"),
      described_class.edge(id: "e3", sources: ["a"], targets: ["d"]),
    ]
    described_class.apply_port_heights!(children, edges)
    by_id = children.to_h { |child| [child["id"], child] }
    # the two thick edges share one trunk anchor; the thin edge gets its own
    expect(by_id["a"]["height"]).to eq(56)
    expect(by_id["b"]["height"]).to eq(40)
    expect(by_id["d"]["height"]).to eq(40)
  end

  it "widens layer spacing for wide labels and many routes" do
    spacing = lambda do |edges|
      described_class.layout_options(edges)["elk.layered.spacing.nodeNodeBetweenLayers"]
    end
    narrow = [described_class.edge(id: "e", sources: ["a"], targets: ["b"],
                                   labels: [{ "text" => "name" }])]
    expect(spacing.call(narrow)).to eq("120")
    wide = [described_class.edge(
      id: "e", sources: ["a"], targets: ["b"],
      labels: [{ "text" => "representation_relationship_with_transformation" }]
    )]
    expect(spacing.call(wide)).to eq("371")
    many = Array.new(40) do |index|
      described_class.edge(id: "e#{index}", sources: ["a"], targets: ["b"])
    end
    expect(spacing.call(many)).to eq("200")
  end

  it "omits default node fields and normalizes ends and labels" do
    node = described_class.node(
      id: "n",
      content: [described_class.label("x")],
      stroke: "solid", bars: "none", frame: "none", divider: false
    )
    expect(node.keys).to eq(%w[id width height shape content])
    edge = described_class.edge(
      id: "e", sources: ["n"], targets: ["n"],
      ends: { source: "none", target: "open-arrow" },
      labels: [{ text: "x", side: "above", offset: nil }]
    )
    expect(edge["ends"]).to eq("target" => "open-arrow")
    expect(edge["labels"]).to eq([{ "text" => "x", "side" => "above" }])
    no_ends = described_class.edge(id: "e2", sources: ["n"], targets: ["n"])
    expect(no_ends).not_to have_key("ends")
    expect(no_ends["labels"]).to eq([])
  end

  it "sanitizes node ids for XML" do
    expect(described_class.sanitize_id("xref-geom.point")).to eq(
      "xref-geom.point",
    )
    expect(described_class.sanitize_id("a b/c")).to eq("a_b_c")
    expect(described_class.sanitize_id("9lives")).to eq("n-9lives")
  end

  it "rejects a wrong version, notation or unknown fields" do
    bad = JSON.parse(JSON.generate(document))
    bad["dim"] = "0.1"
    expect(described_class.errors(bad).join).to include('must be "0.2"')
    bad = JSON.parse(JSON.generate(document))
    bad["extra"] = 1
    expect(described_class.errors(bad).join).to include("unknown field")
    bad = JSON.parse(JSON.generate(document))
    bad["graph"]["children"].first["paint"] = "red"
    expect(described_class.errors(bad).join).to include("unknown field")
  end

  it "rejects bad node enums, sizes and content" do
    bad = JSON.parse(JSON.generate(document))
    node = bad["graph"]["children"].first
    node["shape"] = "diamond"
    node["stroke"] = "dotted"
    node["bars"] = "top"
    node["frame"] = "double"
    node["divider"] = "yes"
    node["width"] = 0
    node["content"] = [described_class.label("x", "rename")]
    errors = described_class.errors(bad).join("\n")
    expect(errors).to include("shape must be one of")
    expect(errors).to include("stroke must be one of")
    expect(errors).to include("bars must be one of")
    expect(errors).to include("frame must be one of")
    expect(errors).to include("divider must be a boolean")
    expect(errors).to include("width must be a positive number")
    expect(errors).to include("role must be one of")
  end

  it "rejects dangling edge endpoints, bad edge enums and labels" do
    bad = JSON.parse(JSON.generate(document))
    edge = bad["graph"]["edges"].first
    edge["targets"] = ["missing"]
    edge["style"] = "uml"
    edge["line"] = "wavy"
    edge["ends"] = { "target" => "triangle" }
    edge["labels"] = [
      { "text" => "x", "placement" => "somewhere", "side" => "inside" },
    ]
    edge["link"] = { "href" => "" }
    errors = described_class.errors(bad).join("\n")
    expect(errors).to include("is not a node id")
    expect(errors).to include("style must be one of")
    expect(errors).to include("line must be one of")
    expect(errors).to include("target must be one of")
    expect(errors).to include("placement must be")
    expect(errors).to include("side must be one of")
    expect(errors).to include("href must be a non-empty String")
  end

  it "rejects duplicate ids" do
    bad = JSON.parse(JSON.generate(document))
    bad["graph"]["children"] << bad["graph"]["children"].first.dup
    bad["graph"]["edges"] << bad["graph"]["edges"].first.dup
    errors = described_class.errors(bad).join("\n")
    expect(errors).to include("duplicate node id")
    expect(errors).to include("duplicate edge id")
  end

  it "accepts 0.0..1.0 fractional label placements and links" do
    good = JSON.parse(JSON.generate(document))
    edge = good["graph"]["edges"].first
    edge["labels"] = [
      { "text" => "a", "placement" => 0.25, "side" => "left",
        "offset" => 4, "role" => "role" },
      { "text" => "b", "placement" => 1.0, "side" => "right" },
    ]
    edge["link"] = { "href" => "1", "title" => "t", "target" => "_blank" }
    good["graph"]["children"].first["link"] = { "href" => "2" }
    expect(described_class.errors(good)).to eq([])
  end
end
