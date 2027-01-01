# frozen_string_literal: true

require "spec_helper"
require "json"

RSpec.describe Expressir::Interop::Expressg::EntityLevel do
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

  def node_by_id(document, id)
    document["graph"]["children"].find { |node| node["id"] == id }
  end

  def edge_by_id(document, id)
    document["graph"]["edges"].find { |edge| edge["id"] == id }
  end

  def node_text(node)
    node["content"].map { |block| block["text"] }
  end

  def edge_labels(edge)
    edge["labels"].map { |label| label["text"] }
  end

  def document_for(schema, repository: nil)
    described_class.new(schema, repository: repository).export
  end

  let(:j1_repo) { parse_fixture("annex_j1") }
  let(:j1_schema) { j1_repo.schemas.first }
  let(:j1) { document_for(j1_schema) }

  it "emits a DIM 0.2 document with title and description" do
    expect(j1["dim"]).to eq("0.2")
    expect(j1["notation"]).to eq("express-g")
    expect(j1["title"]).to eq(
      "Complete entity level diagram of example (Page 1 of 1)",
    )
    expect(j1["description"]).to eq(
      "EXPRESS-G entity level diagram of schema example",
    )
    expect(Expressir::Interop::Expressg::Dim.errors(j1)).to be_empty
  end

  it "exposes the Expressg module facade helpers" do
    expect(Expressir::Interop::Expressg.entity_level(j1_schema)).to eq(j1)
    expect(Expressir::Interop::Expressg.entity_json(j1_schema))
      .to eq(described_class.new(j1_schema).export_json)
    plan = Expressir::Interop::Expressg.page_plan(j1_schema)
    expect(plan).to be_a(Expressir::Interop::Expressg::PagePlan)
    expect(Expressir::Interop::Expressg.pages(j1_schema, max_nodes: 2).length)
      .to eq(3)
  end

  it "matches the Annex J golden documents" do
    {
      "annex_j1" => "j1_entity",
      "annex_j2" => "j2_entity",
      "annex_j3" => "j3_entity",
      "annex_j4" => "j4_entity",
    }.each do |fixture, golden_name|
      schema = parse_fixture(fixture).schemas.first
      expect(document_for(schema)).to eq(golden(golden_name))
    end
  end

  it "validates every golden via the DIM 0.2 structural validator" do
    %w[j1_entity j2_entity j3_entity j4_entity].each do |name|
      document = golden(name)
      expect(Expressir::Interop::Expressg::Dim.errors(document)).to be_empty
    end
  end

  it "validates against dim-0.2.schema.json when the schema is present" do
    begin
      require "json_schemer"
    rescue LoadError
      skip "json_schemer not available"
    end
    schema_path = ENV["DIM_0_2_SCHEMA"] || File.expand_path(
      "../../../../../../etassia/docs/dim/dim-0.2.schema.json", __dir__
    )
    skip "dim-0.2.schema.json not available" unless File.exist?(schema_path)

    schemer = JSONSchemer.schema(File.read(schema_path))
    j1_repo.schemas.each do |schema|
      errors = schemer.validate(document_for(schema)).to_a
      expect(errors).to be_empty, errors.map { |e| e["error"] }.join("\n")
    end
  end

  it "is deterministic: repeated export_json is byte-identical" do
    first = described_class.new(j1_schema).export_json
    second = described_class.new(j1_schema).export_json
    expect(second).to eq(first)
    parsed = JSON.parse(described_class.new(j1_schema).export_json)
    expect(described_class.new(j1_schema).export).to eq(parsed)
  end

  it "draws entities, simple types, defined types and subtype constraints" do
    expect(j1["graph"]["children"].map { |node| node["id"] }).to eq(
      %w[
        entity-person entity-female entity-male type-date type-hair_type
        sc-sc_person simple-STRING simple-INTEGER
      ],
    )
    person = node_by_id(j1, "entity-person")
    expect(person["shape"]).to eq("rect")
    expect(node_text(person)).to eq(["person"])
    expect(node_by_id(j1, "simple-STRING")).to include(
      "shape" => "rect", "bars" => "right",
    )
    expect(node_text(node_by_id(j1, "simple-INTEGER"))).to eq(["INTEGER"])
    expect(node_by_id(j1, "type-date")).to include(
      "shape" => "rect", "stroke" => "dashed",
    )
    expect(node_text(node_by_id(j1, "type-date"))).to eq(["date"])
  end

  it "draws an enumeration as dashed with right bars and no literal list" do
    hair = node_by_id(j1, "type-hair_type")
    expect(hair).to include("stroke" => "dashed", "bars" => "right")
    expect(node_text(hair)).to eq(["hair_type"])
    expect(JSON.generate(j1)).not_to include("blonde")
  end

  it "draws defined type representations with cardinality at the source" do
    edge = edge_by_id(j1, "type-date-repr")
    expect(edge).to include(
      "sources" => ["type-date"], "targets" => ["simple-INTEGER"],
      "line" => "solid", "ends" => { "target" => "open-circle" }
    )
    expect(edge_labels(edge)).to eq(["A[1:3]"])
    expect(edge["labels"].first).to include(
      "placement" => "source", "side" => "above",
    )
  end

  it "draws explicit attributes as solid lines with role names and circles" do
    edge = edge_by_id(j1, "attr-person-first_name")
    expect(edge).to include(
      "sources" => ["entity-person"], "targets" => ["simple-STRING"],
      "line" => "solid", "ends" => { "target" => "open-circle" }
    )
    expect(edge_labels(edge)).to eq(["first_name"])
    expect(edge["labels"].first).to include(
      "placement" => "source", "side" => "above",
    )
  end

  it "draws optional attributes as dashed lines" do
    edge = edge_by_id(j1, "attr-person-nickname")
    expect(edge["line"]).to eq("dashed")
    expect(edge["ends"]).to eq("target" => "open-circle")
    expect(edge_labels(edge)).to eq(["nickname"])
  end

  it "draws self-loop attributes with direct inverse on the opposite side" do
    edge = edge_by_id(j1, "attr-person-children")
    expect(edge["sources"]).to eq(["entity-person"])
    expect(edge["targets"]).to eq(["entity-person"])
    expect(edge["ends"]).to eq("target" => "open-circle")
    expect(edge["labels"]).to eq([
                                   { "text" => "children S[0:?]", "placement" => "source",
                                     "side" => "above" },
                                   { "text" => "(INV) parents S[0:2]", "placement" => "source",
                                     "side" => "below" },
                                 ])
  end

  it "merges a direct inverse into the explicit attribute line" do
    edge = edge_by_id(j1, "attr-male-wife")
    expect(edge["line"]).to eq("dashed")
    expect(edge["sources"]).to eq(["entity-male"])
    expect(edge["targets"]).to eq(["entity-female"])
    expect(edge_labels(edge)).to eq(["wife", "(INV) husband S[0:1]"])
    expect(edge["labels"].map { |label| label["side"] }).to eq(
      %w[above below],
    )
    expect(edge_by_id(j1, "inverse-female-husband")).to be_nil
  end

  it "labels derived attributes with (DER)" do
    edge = edge_by_id(j1, "derived-person-age")
    expect(edge["sources"]).to eq(["entity-person"])
    expect(edge["targets"]).to eq(["simple-INTEGER"])
    expect(edge_labels(edge)).to eq(["(DER) age"])
    expect(edge["ends"]).to eq("target" => "open-circle")
  end

  it "draws subtype edges thick with the circle at the subtype end and " \
     "one ONEOF branch marker per branch group" do
    %w[subtype-female-0 subtype-male-0].each do |id|
      edge = edge_by_id(j1, id)
      expect(edge).to include(
        "sources" => ["entity-person"], "line" => "thick",
        "ends" => { "target" => "open-circle" }
      )
    end
    marked = edge_by_id(j1, "subtype-female-0")
    expect(edge_labels(marked)).to eq(["1"])
    expect(marked["labels"].first).to include(
      "placement" => "source", "side" => "above",
    )
    expect(edge_labels(edge_by_id(j1, "subtype-male-0"))).to eq([])
    expect(marked["targets"]).to eq(["entity-female"])
    expect(edge_by_id(j1, "subtype-male-0")["targets"]).to eq(
      ["entity-male"],
    )
  end

  it "draws the subtype constraint as an ellipse with dashed arrows" do
    constraint = node_by_id(j1, "sc-sc_person")
    expect(constraint["shape"]).to eq("ellipse")
    expect(node_text(constraint)).to eq(["*sc_person"])
    edge = edge_by_id(j1, "sc-sc_person-super")
    expect(edge).to include(
      "sources" => ["sc-sc_person"], "targets" => ["entity-person"],
      "line" => "dashed", "ends" => { "target" => "open-arrow" }
    )
    expect(edge["labels"]).to eq([])
  end

  it "emits the j-example1 entity diagram with inter-schema reference " \
     "symbols, frames and renames" do
    repo = parse_fixture("j_example1")
    top = repo.schemas.find { |schema| schema.id == "top" }
    document = described_class.new(top, repository: repo).export
    expect(document).to eq(golden("example1_entity"))
    expect(Expressir::Interop::Expressg::Dim.errors(document)).to be_empty

    surface = node_by_id(document, "xref-geom.surface")
    expect(surface).to include(
      "shape" => "rounded", "frame" => "dashed",
    )
    expect(node_text(surface)).to eq(["geom.surface"])

    curve = node_by_id(document, "xref-geom.curve")
    expect(curve).to include("shape" => "rounded", "frame" => "solid")
    expect(node_text(curve)).to eq(["geom.curve"])

    point = node_by_id(document, "xref-geom.point")
    expect(point).to include("shape" => "rounded", "frame" => "solid")
    expect(node_text(point)).to eq(["geom.point", "node"])
    expect(point["content"].last["role"]).to eq("member")

    {
      "attr-face-loc" => "xref-geom.surface",
      "attr-edge-loc" => "xref-geom.curve",
      "attr-vertex-loc" => "xref-geom.point",
    }.each do |edge_id, target|
      edge = edge_by_id(document, edge_id)
      expect(edge["targets"]).to eq([target])
      expect(edge["ends"]).to eq("target" => "open-circle")
      expect(edge_labels(edge)).to eq(["loc"])
    end

    constraint = node_by_id(document, "sc-sc_loop")
    expect(constraint["shape"]).to eq("ellipse")
    expect(node_text(constraint)).to eq(["(ABS)", "*sc_loop"])
    %w[subtype-eloop-0 subtype-vloop-0].each do |id|
      edge = edge_by_id(document, id)
      expect(edge["sources"]).to eq(["entity-loop"])
      expect(edge["line"]).to eq("thick")
    end
    expect(edge_labels(edge_by_id(document, "subtype-eloop-0"))).to eq(["1"])
    expect(edge_labels(edge_by_id(document, "subtype-vloop-0"))).to eq([])
  end

  it "emits the relationship-sampler rules (scls-j2)" do
    j2_schema = parse_fixture("annex_j2").schemas.first
    j2 = document_for(j2_schema)

    choice = node_by_id(j2, "type-choice")
    expect(choice).to include("stroke" => "dashed", "bars" => "left")
    expect(node_text(choice)).to eq(["choice"])

    select_edges = j2["graph"]["edges"]
      .select { |edge| edge["sources"] == ["type-choice"] }
    expect(select_edges.map { |edge| edge["targets"] }).to contain_exactly(
      ["entity-an_ent"], ["type-name"]
    )
    expect(select_edges).to all(include(
                                  "line" => "solid", "ends" => { "target" => "open-circle" },
                                  "labels" => []
                                ))

    strings = node_by_id(j2, "type-strings")
    expect(strings).to include("stroke" => "dashed")
    expect(node_text(strings)).to eq(["strings"])
    repr = edge_by_id(j2, "type-strings-repr")
    expect(repr["targets"]).to eq(["simple-STRING"])
    expect(edge_labels(repr)).to eq(["L[1:?]"])

    values = edge_by_id(j2, "attr-from_ent-values")
    expect(edge_labels(values)).to eq(["values *A[1:3]"])
    expect(values["targets"]).to eq(["simple-REAL"])

    description = edge_by_id(j2, "attr-from_ent-description")
    expect(description["line"]).to eq("dashed")
    expect(description["targets"]).to eq(["entity-to_ent"])

    name_repr = edge_by_id(j2, "type-name-repr")
    expect(name_repr["targets"]).to eq(["simple-STRING"])
    expect(name_repr["labels"]).to eq([])

    %w[attr-sub_1-attr attr-to_ent-text].each do |id|
      edge = edge_by_id(j2, id)
      expect(edge["ends"]).to eq("target" => "open-circle")
    end
  end

  it "emits the subtype/supertype tree rules (scls-j3)" do
    schema = parse_fixture("annex_j3").schemas.first
    document = document_for(schema)
    constraint = node_by_id(document, "sc-sc_sub2")
    expect(constraint["shape"]).to eq("ellipse")
    expect(node_text(constraint)).to eq(["(ABS)", "*sc_sub2"])

    %w[subtype-sub3-0 subtype-sub4-0].each do |id|
      edge = edge_by_id(document, id)
      expect(edge["sources"]).to eq(["entity-sub2"])
      expect(edge["line"]).to eq("thick")
      expect(edge["ends"]).to eq("target" => "open-circle")
    end
    expect(edge_labels(edge_by_id(document, "subtype-sub3-0"))).to eq(["1"])
    expect(edge_labels(edge_by_id(document, "subtype-sub4-0"))).to eq([])
    %w[subtype-sub1-0 subtype-sub2-0 subtype-sub5-0].each do |id|
      expect(edge_labels(edge_by_id(document, id))).to eq([])
    end
    super_edge = edge_by_id(document, "sc-sc_sub2-super")
    expect(super_edge).to include(
      "targets" => ["entity-sub2"], "line" => "dashed",
      "ends" => { "target" => "open-arrow" }
    )
  end

  it "emits the attribute redeclaration rules (scls-j4)" do
    schema = parse_fixture("annex_j4").schemas.first
    document = document_for(schema)
    expect(edge_labels(edge_by_id(document, "attr-sub_a-attr")))
      .to eq(["(RT) attr"])
    expect(edge_labels(edge_by_id(document, "attr-sub_b-num")))
      .to eq(["(RT) num"])
    expect(edge_by_id(document, "attr-sub_a-attr")["targets"])
      .to eq(["entity-sub_b"])
    expect(edge_by_id(document, "attr-sub_b-num")["targets"])
      .to eq(["simple-REAL"])
    expect(edge_by_id(document, "attr-sup_b-num")["line"]).to eq("dashed")
    expect(edge_by_id(document, "attr-sub_b-num")["line"]).to eq("solid")
  end

  it "emits constructed type, extensible, generic_entity, where and " \
     "constraint markers" do
    repo = Expressir::Express::Parser.from_exp(<<~EXP)
      SCHEMA features;
      TYPE ex_sel = EXTENSIBLE SELECT (a, b); END_TYPE;
      TYPE ext_sel = SELECT BASED_ON ex_sel WITH (c); END_TYPE;
      TYPE ex_enum = EXTENSIBLE ENUMERATION OF (x, y); END_TYPE;
      TYPE ext_enum = ENUMERATION BASED_ON ex_enum WITH (z); END_TYPE;
      TYPE ge_sel = EXTENSIBLE GENERIC_ENTITY SELECT; END_TYPE;
      TYPE constrained = INTEGER; WHERE wr1 : SELF > 0; END_TYPE;
      ENTITY s; END_ENTITY;
      ENTITY a ABSTRACT SUPERTYPE OF (ONEOF(b, c)) SUBTYPE OF (s);
        x : INTEGER;
        UNIQUE ur1 : x;
        WHERE wr1 : x > 0;
      END_ENTITY;
      ENTITY b SUBTYPE OF (a); END_ENTITY;
      ENTITY c SUBTYPE OF (a); END_ENTITY;
      ENTITY s2; END_ENTITY;
      ENTITY a2 SUPERTYPE OF (b2 AND c2) SUBTYPE OF (s2); END_ENTITY;
      ENTITY b2 SUBTYPE OF (a2); END_ENTITY;
      ENTITY c2 SUBTYPE OF (a2); END_ENTITY;
      ENTITY ae ABSTRACT; END_ENTITY;
      RULE r FOR (s); WHERE wr1 : TRUE; END_RULE;
      SUBTYPE_CONSTRAINT sc_gender FOR s;
        TOTAL_OVER(b, c);
        ONEOF(b, c);
      END_SUBTYPE_CONSTRAINT;
      SUBTYPE_CONSTRAINT sc_abs FOR ae;
        ABSTRACT;
      END_SUBTYPE_CONSTRAINT;
      END_SCHEMA;
    EXP
    schema = repo.schemas.first
    document = document_for(schema)

    expect(node_text(node_by_id(document, "type-ex_sel")))
      .to eq(["(EX) ex_sel"])
    expect(node_by_id(document, "type-ex_sel")).to include(
      "stroke" => "dashed", "bars" => "left",
    )
    expect(node_text(node_by_id(document, "type-ge_sel")))
      .to eq(["(EX) *ge_sel"])
    expect(node_text(node_by_id(document, "type-ex_enum")))
      .to eq(["(EX) ex_enum"])
    expect(node_by_id(document, "type-ex_enum")).to include(
      "stroke" => "dashed", "bars" => "right",
    )
    expect(node_text(node_by_id(document, "type-constrained")))
      .to eq(["*constrained"])

    extension = edge_by_id(document, "extend-ext_sel")
    expect(extension).to include(
      "sources" => ["type-ex_sel"], "targets" => ["type-ext_sel"],
      "line" => "thick", "ends" => { "target" => "open-circle" }
    )
    enum_extension = edge_by_id(document, "extend-ext_enum")
    expect(enum_extension).to include(
      "sources" => ["type-ex_enum"], "targets" => ["type-ext_enum"],
      "line" => "thick", "ends" => { "target" => "open-circle" }
    )

    expect(node_text(node_by_id(document, "entity-a"))).to eq(["(ABS)", "a"])
    expect(node_text(node_by_id(document, "entity-ae"))).to eq(["(AE)", "ae"])
    expect(node_text(node_by_id(document, "entity-s"))).to eq(["*s"])
    expect(edge_labels(edge_by_id(document, "attr-a-x"))).to eq(["*x"])

    expect(edge_labels(edge_by_id(document, "subtype-b-0"))).to eq(["1"])
    expect(edge_labels(edge_by_id(document, "subtype-c-0"))).to eq([])
    %w[subtype-b2-0 subtype-c2-0].each do |id|
      expect(edge_by_id(document, id)["sources"]).to eq(["entity-a2"])
    end
    expect(edge_labels(edge_by_id(document, "subtype-b2-0"))).to eq(["&"])
    expect(edge_labels(edge_by_id(document, "subtype-c2-0"))).to eq([])

    total = %w[
      sc-sc_gender-total-b sc-sc_gender-total-c
    ].map { |id| edge_by_id(document, id) }
    expect(total).to all(include(
                           "sources" => ["sc-sc_gender"], "line" => "solid",
                           "ends" => { "target" => "open-arrow" }
                         ))
    expect(total.map { |edge| edge["targets"] }).to contain_exactly(
      ["entity-b"], ["entity-c"]
    )
    abs_constraint = node_by_id(document, "sc-sc_abs")
    expect(node_text(abs_constraint)).to eq(["(ABS)", "sc_abs"])
    expect(edge_by_id(document, "sc-sc_abs-super")).to include(
      "line" => "dashed", "ends" => { "target" => "open-arrow" },
    )
  end

  it "draws every simple and generalized data type symbol with right bars" do
    repo = Expressir::Express::Parser.from_exp(<<~EXP)
      SCHEMA simples;
      ENTITY e;
        agg : AGGREGATE OF INTEGER;
        g : GENERIC;
        ge : GENERIC_ENTITY;
        l : LOGICAL;
        b : BOOLEAN;
        bin : BINARY;
        n : NUMBER;
        r : REAL;
        s : STRING;
      END_ENTITY;
      END_SCHEMA;
    EXP
    document = document_for(repo.schemas.first)
    expected = %w[
      INTEGER GENERIC GENERIC_ENTITY LOGICAL BOOLEAN BINARY NUMBER REAL
      STRING
    ]
    expected.each do |name|
      node = node_by_id(document, "simple-#{name}")
      expect(node).to include("shape" => "rect", "bars" => "right")
      expect(node_text(node)).to eq([name])
    end
    expect(edge_labels(edge_by_id(document, "attr-e-agg"))).to eq(["agg []"])
    expect(edge_by_id(document, "attr-e-agg")["targets"])
      .to eq(["simple-INTEGER"])
  end

  it "labels a renamed redeclaration old > new and draws an indirect " \
     "inverse with (entity.attribute)" do
    repo = Expressir::Express::Parser.from_exp(<<~EXP)
      SCHEMA decl;
      ENTITY p; x : INTEGER; END_ENTITY;
      ENTITY q SUBTYPE OF (p);
        SELF\\p.x RENAMED y : INTEGER;
      END_ENTITY;
      ENTITY a; b_ref : b; END_ENTITY;
      ENTITY b; END_ENTITY;
      ENTITY c;
      INVERSE
        a_inv : SET [0:?] OF a FOR b_ref;
      END_ENTITY;
      END_SCHEMA;
    EXP
    document = document_for(repo.schemas.first)
    expect(edge_labels(edge_by_id(document, "attr-q-y")))
      .to eq(["(RT) x > y"])
    inverse = edge_by_id(document, "inverse-c-a_inv")
    expect(inverse).to include(
      "sources" => ["entity-a"], "targets" => ["entity-c"],
      "line" => "solid", "ends" => { "target" => "open-circle" }
    )
    expect(edge_labels(inverse)).to eq(
      ["(INV) a_inv S[0:?]", "(a.b_ref)"],
    )
  end

  it "never emits an edge to a missing node or a source-end glyph" do
    node_ids = j1["graph"]["children"].map { |node| node["id"] }
    j1["graph"]["edges"].each do |edge|
      edge["sources"].each { |source| expect(node_ids).to include(source) }
      edge["targets"].each { |target| expect(node_ids).to include(target) }
      expect(edge["ends"].keys).to eq(["target"])
      expect(edge["ends"]["target"]).to match(/\Aopen-(circle|arrow)\z/)
    end
  end
end
