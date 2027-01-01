# frozen_string_literal: true

require "spec_helper"
require "json"

# Annex D figure audit (ISO 10303-11:2004 Annex D, fig-d1..fig-d26):
# maps each normative EXPRESS-G formation to the emitter's DIM 0.2
# output. Entity-level goldens live in entity_level_spec.rb and the
# schema-level goldens in schema_level_spec.rb; this suite asserts the
# formation behind each figure (including the multi-page composition of
# fig-d1/fig-d2 and the TOTAL_OVER diagram of fig-d21) and the
# documented Annex D constraint/supertype-expression marks.
RSpec.describe "EXPRESS-G Annex D figure audit" do # rubocop:disable RSpec/DescribeClass
  def parse_fixture(name)
    path = File.expand_path(
      "../../../fixtures/expressg/#{name}.exp", __dir__
    )
    Expressir::Express::Parser.from_file(path)
  end

  def parse_exp(source)
    Expressir::Express::Parser.from_exp(source)
  end

  def document_for(schema, repository: nil)
    Expressir::Interop::Expressg::EntityLevel.new(
      schema, repository: repository
    ).export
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

  def pages_for(schema, remarks:, repository: nil)
    plan = Expressir::Interop::Expressg::PagePlan.from_remarks(
      schema_id: schema.id.to_s, remarks: remarks, base_dir: nil,
      known_schemas: [schema.id.to_s]
    )
    Expressir::Interop::Expressg::Pages.new(
      schema, plan: plan, repository: repository
    ).export
  end

  describe "fig-d1, fig-d2, fig-d15: complete entity diagram across pages" do
    let(:repo) { parse_fixture("annex_j1") }
    let(:schema) { repo.schemas.first }
    let(:first_page) do
      <<~REMARK
        [[example_expg1]]
        [.svgmap]
        ====
        image::example_page1.svg[]

        * <<express:example.person>>; 1
        * <<express:example.female>>; 2
        * <<express:example.male>>; 3
        * <<express:example.hair_type>>; 4
        * <<express:example.sc_person>>; 5
        ====
      REMARK
    end
    let(:second_page) do
      <<~REMARK
        [[example_expg2]]
        [.svgmap]
        ====
        image::example_page2.svg[]

        * <<express:example.date>>; 1
        ====
      REMARK
    end
    let(:documents) do
      pages_for(schema, remarks: [first_page, second_page], repository: repo)
    end

    it "emits the two complete pages with Page X of N titles" do
      expect(documents.map { |document| document["title"] }).to eq([
                                                                     "Complete entity level diagram of example (Page 1 of 2)",
                                                                     "Complete entity level diagram of example (Page 2 of 2)",
                                                                   ])
    end

    it "terminates the cross-page line in a rounded page,ref name box " \
       "and the reciprocal page,ref (origin) box" do
      first, second = documents
      origin = first["graph"]["children"]
        .find { |node| node["shape"] == "rounded" }
      expect(origin["id"]).to eq("origin-1-2-1")
      expect(node_text(origin).first).to match(/\A2,\d+ date\z/)

      birth = edge_by_id(first, "attr-person-birth_date")
      expect(birth["targets"]).to eq([origin["id"]])
      expect(birth["ends"]).to eq("target" => "open-circle")
      expect(edge_labels(birth)).to eq(["birth_date"])

      target = second["graph"]["children"]
        .find { |node| node["shape"] == "rounded" }
      expect(target["id"]).to eq("target-2-1")
      expect(node_text(target).first).to match(/\A2,\d+ \(1\)\z/)

      attach = edge_by_id(second, "pageref-2-1-attach")
      expect(attach).to include(
        "sources" => [target["id"]], "targets" => ["type-date"],
        "line" => "solid", "ends" => { "target" => "open-circle" }
      )
      date = node_by_id(second, "type-date")
      expect(date).to include("stroke" => "dashed")
      expect(node_text(date)).to eq(["date"])
      representation = edge_by_id(second, "type-date-repr")
      expect(edge_labels(representation)).to eq(["A[1:3]"])
      expect(representation["ends"]).to eq("target" => "open-circle")
    end

    it "lists multiple origin pages in the target page reference box" do
      refs_repo = parse_exp(<<~EXP)
        SCHEMA refs;
          ENTITY a; c_ref : c; END_ENTITY;
          ENTITY b; c_ref : c; END_ENTITY;
          ENTITY c; END_ENTITY;
        END_SCHEMA;
      EXP
      refs_schema = refs_repo.schemas.first
      remarks = [
        "[[refs_expg1]]\n[.svgmap]\n====\nimage::p1.svg[]\n\n" \
        "* <<express:refs.a>>; 1\n====",
        "[[refs_expg2]]\n[.svgmap]\n====\nimage::p2.svg[]\n\n" \
        "* <<express:refs.b>>; 1\n====",
        "[[refs_expg3]]\n[.svgmap]\n====\nimage::p3.svg[]\n\n" \
        "* <<express:refs.c>>; 1\n====",
      ]
      pages = pages_for(refs_schema, remarks: remarks, repository: refs_repo)
      expect(pages.map { |document| document["title"] }).to eq([
                                                                 "Complete entity level diagram of refs (Page 1 of 3)",
                                                                 "Complete entity level diagram of refs (Page 2 of 3)",
                                                                 "Complete entity level diagram of refs (Page 3 of 3)",
                                                               ])
      expect(node_text(pages[2]["graph"]["children"]
        .find { |node| node["shape"] == "rounded" })).to eq(["3,1 (1,2)"])
    end

    it "marks a domain-rule constrained inverse role with * (fig-d1)" do
      rules_repo = parse_exp(<<~EXP)
        SCHEMA domain_rules;
        ENTITY person;
          children : SET [0:?] OF person;
        INVERSE
          parents : SET [0:2] OF person FOR children;
        END_ENTITY;
        ENTITY female SUBTYPE OF (person);
        INVERSE
          husband : SET [0:1] OF male FOR wife;
        WHERE
          wr1 : SIZEOF(husband) <= 1;
        END_ENTITY;
        ENTITY male SUBTYPE OF (person);
          wife : OPTIONAL female;
        END_ENTITY;
        END_SCHEMA;
      EXP
      document = document_for(rules_repo.schemas.first)
      expect(edge_labels(edge_by_id(document, "attr-male-wife")))
        .to eq(["wife", "(INV) *husband S[0:1]"])
    end
  end

  describe "fig-d3 .. fig-d11: definition symbols" do
    it "draws simple and generic entity types with the right double rule" do
      repo = parse_exp(<<~EXP)
        SCHEMA symbols;
        ENTITY e; ge : GENERIC_ENTITY; s : STRING; END_ENTITY;
        END_SCHEMA;
      EXP
      document = document_for(repo.schemas.first)
      %w[GENERIC_ENTITY STRING].each do |name|
        node = node_by_id(document, "simple-#{name}")
        expect(node).to include("shape" => "rect", "bars" => "right")
        expect(node_text(node)).to eq([name])
      end
    end

    it "draws select and enumeration as dashed boxes with left/right " \
       "rules and the abbreviated defined-type symbol (fig-d5..fig-d7)" do
      repo = parse_exp(<<~EXP)
        SCHEMA constructed;
        ENTITY a; END_ENTITY;
        TYPE choice = SELECT (a); END_TYPE;
        TYPE hair = ENUMERATION OF (blonde, brown); END_TYPE;
        END_SCHEMA;
      EXP
      document = document_for(repo.schemas.first)
      select_node = node_by_id(document, "type-choice")
      expect(select_node).to include("stroke" => "dashed", "bars" => "left")
      expect(node_text(select_node)).to eq(["choice"])
      enum_node = node_by_id(document, "type-hair")
      expect(enum_node).to include("stroke" => "dashed", "bars" => "right")
      expect(node_text(enum_node)).to eq(["hair"])
      expect(JSON.generate(document)).not_to include("blonde")
    end

    it "draws extensible constructed types and their thick extension " \
       "lines with circles at the extensions (fig-d8, fig-d18)" do
      repo = parse_exp(<<~EXP)
        SCHEMA extensions;
        ENTITY x; END_ENTITY;
        ENTITY y; END_ENTITY;
        TYPE a_select = EXTENSIBLE SELECT (x, y); END_TYPE;
        TYPE an_extension = SELECT BASED_ON a_select WITH (x); END_TYPE;
        TYPE ext_extension = SELECT BASED_ON a_select WITH (y); END_TYPE;
        END_SCHEMA;
      EXP
      document = document_for(repo.schemas.first)
      expect(node_text(node_by_id(document, "type-a_select")))
        .to eq(["(EX) a_select"])
      expect(node_by_id(document, "type-a_select")).to include(
        "stroke" => "dashed", "bars" => "left",
      )
      %w[an_extension ext_extension].each do |name|
        edge = edge_by_id(document, "extend-#{name}")
        expect(edge).to include(
          "sources" => ["type-a_select"],
          "targets" => ["type-#{name}"],
          "line" => "thick",
          "ends" => { "target" => "open-circle" },
        )
      end
    end

    it "draws defined types dashed, entities solid and subtype constraints " \
       "as ellipses (fig-d9..fig-d11)" do
      repo = parse_fixture("annex_j3")
      document = document_for(repo.schemas.first)
      expect(node_by_id(document, "entity-sub2"))
        .to include("shape" => "rect")
      expect(node_by_id(document, "sc-sc_sub2"))
        .to include("shape" => "ellipse")
    end
  end

  describe "fig-d12 .. fig-d14, fig-d17, fig-d25, fig-d26: " \
           "lines and schema level" do
    it "uses solid, dashed and thick lines for the relationship kinds " \
       "(fig-d13)" do
      repo = parse_fixture("annex_j2")
      document = document_for(repo.schemas.first)
      expect(edge_by_id(document, "attr-from_ent-description")["line"])
        .to eq("dashed")
      expect(edge_by_id(document, "attr-from_ent-values")["line"])
        .to eq("solid")
      expect(edge_by_id(document, "attr-to_ent-text")["ends"])
        .to eq("target" => "open-circle")
      expect(edge_by_id(document, "attr-from_ent-values")["ends"])
        .to eq("target" => "open-circle")
    end

    it "labels role names and cardinalities on relationship lines " \
       "(fig-d14, fig-d17)" do
      repo = parse_fixture("annex_j2")
      document = document_for(repo.schemas.first)
      expect(edge_labels(edge_by_id(document, "attr-from_ent-values")))
        .to eq(["values *A[1:3]"])
      expect(edge_labels(edge_by_id(document, "type-strings-repr")))
        .to eq(["L[1:?]"])
      expect(edge_labels(edge_by_id(document, "attr-sub_2-pick")))
        .to eq(["pick"])
      expect(edge_by_id(document, "attr-sub_2-pick")["ends"])
        .to eq("target" => "open-circle")
    end

    it "draws schema boxes with a divider and USE/REFERENCE interfaces " \
       "with names and renames (fig-d25, fig-d26)" do
      repo = parse_fixture("j_example2")
      document = Expressir::Interop::Expressg::SchemaLevel.new(
        repo.schemas, repository: repo
      ).export
      expect(document["graph"]["children"].length).to eq(6)
      expect(document["graph"]["children"]).to all(include("shape" => "rect", "divider" => true))
      lines = document["graph"]["edges"].group_by { |edge| edge["line"] }
      expect(lines["solid"].length).to eq(3)
      expect(lines["dashed"].length).to eq(5)

      example = parse_fixture("j_example1")
      schema_doc = Expressir::Interop::Expressg::SchemaLevel.new(
        example.schemas, repository: example
      ).export
      use = schema_doc["graph"]["edges"]
        .find { |edge| edge["id"].start_with?("use-") }
      expect(use["labels"].map { |label| label["text"] })
        .to contain_exactly("curve", "point > node")
      reference = schema_doc["graph"]["edges"]
        .find { |edge| edge["id"].start_with?("reference-") }
      expect(reference["labels"].map { |label| label["text"] })
        .to eq(["surface"])
    end
  end

  describe "fig-d16, fig-d24: inter-schema reference symbols" do
    it "frames USEd definitions solid and REFERENCEd definitions dashed " \
       "with the rename below the qualified name" do
      repo = parse_fixture("j_example1")
      top = repo.schemas.find { |schema| schema.id == "top" }
      document = document_for(top, repository: repo)
      surface = node_by_id(document, "xref-geom.surface")
      expect(surface).to include("shape" => "rounded", "frame" => "dashed")
      expect(node_text(surface)).to eq(["geom.surface"])
      curve = node_by_id(document, "xref-geom.curve")
      expect(curve).to include("shape" => "rounded", "frame" => "solid")
      expect(node_text(curve)).to eq(["geom.curve"])
      point = node_by_id(document, "xref-geom.point")
      expect(point).to include("shape" => "rounded", "frame" => "solid")
      expect(node_text(point)).to eq(["geom.point", "node"])
    end
  end

  describe "fig-d19, fig-d20, fig-d21, fig-d22, fig-d23: inheritance" do
    it "marks an abstract supertype constraint (ABS) and an abstract " \
       "entity (AE) (fig-d19, fig-d20)" do
      j3 = document_for(parse_fixture("annex_j3").schemas.first)
      expect(node_text(node_by_id(j3, "sc-sc_sub2")))
        .to eq(["(ABS)", "*sc_sub2"])

      repo = parse_exp(<<~EXP)
        SCHEMA abstract_entity;
        ENTITY an_entity ABSTRACT; END_ENTITY;
        END_SCHEMA;
      EXP
      document = document_for(repo.schemas.first)
      expect(node_text(node_by_id(document, "entity-an_entity")))
        .to eq(["(AE)", "an_entity"])
    end

    it "draws the TOTAL_OVER diagram with its dashed supertype line, " \
       "solid coverage lines and ONEOF marker (fig-d21)" do
      repo = parse_exp(<<~EXP)
        SCHEMA gender_tree;
        ENTITY person; END_ENTITY;
        ENTITY male SUBTYPE OF (person); END_ENTITY;
        ENTITY female SUBTYPE OF (person); END_ENTITY;
        SUBTYPE_CONSTRAINT gender FOR person;
          TOTAL_OVER(male, female);
          ONEOF(female, male);
        END_SUBTYPE_CONSTRAINT;
        END_SCHEMA;
      EXP
      document = document_for(repo.schemas.first)
      constraint = node_by_id(document, "sc-gender")
      expect(constraint["shape"]).to eq("ellipse")
      expect(node_text(constraint)).to eq(["*gender"])

      supertype = edge_by_id(document, "sc-gender-super")
      expect(supertype).to include(
        "targets" => ["entity-person"], "line" => "dashed",
        "ends" => { "target" => "open-arrow" }
      )
      coverage = %w[male female].map do |subtype|
        edge_by_id(document, "sc-gender-total-#{subtype}")
      end
      expect(coverage).to all(include(
                                "sources" => ["sc-gender"], "line" => "solid",
                                "ends" => { "target" => "open-arrow" }
                              ))
      subtype_edges = %w[subtype-male-0 subtype-female-0]
        .map { |id| edge_by_id(document, id) }
      expect(subtype_edges).to all(include(
                                     "sources" => ["entity-person"],
                                     "line" => "thick",
                                     "ends" => { "target" => "open-circle" },
                                   ))
      expect(subtype_edges.map { |edge| edge_labels(edge) })
        .to eq([["1"], []])
    end

    it "draws the inheritance tree with one ONEOF branch marker " \
       "(fig-d22)" do
      document = document_for(parse_fixture("annex_j3").schemas.first)
      %w[subtype-sub3-0 subtype-sub4-0].each do |id|
        expect(edge_by_id(document, id)["line"]).to eq("thick")
        expect(edge_by_id(document, id)["ends"])
          .to eq("target" => "open-circle")
      end
      expect(edge_labels(edge_by_id(document, "subtype-sub3-0")))
        .to eq(["1"])
      expect(edge_labels(edge_by_id(document, "subtype-sub4-0")))
        .to eq([])
      %w[subtype-sub1-0 subtype-sub2-0 subtype-sub5-0].each do |id|
        expect(edge_labels(edge_by_id(document, id))).to eq([])
      end
    end

    it "draws redeclared attributes with (RT) (fig-d23)" do
      document = document_for(parse_fixture("annex_j4").schemas.first)
      expect(edge_labels(edge_by_id(document, "attr-sub_a-attr")))
        .to eq(["(RT) attr"])
      expect(edge_labels(edge_by_id(document, "attr-sub_b-num")))
        .to eq(["(RT) num"])
    end
  end

  describe "Annex D supertype expressions and constraint marks (scls-d53, " \
           "Subtype/supertype)" do
    def supertype_document(expression)
      repo = parse_exp(<<~EXP)
        SCHEMA supertypes;
        ENTITY a SUBTYPE OF (sup); END_ENTITY;
        ENTITY b SUBTYPE OF (sup); END_ENTITY;
        ENTITY c SUBTYPE OF (sup); END_ENTITY;
        ENTITY d SUBTYPE OF (sup); END_ENTITY;
        ENTITY e SUBTYPE OF (sup); END_ENTITY;
        ENTITY sup SUPERTYPE OF (#{expression}); END_ENTITY;
        END_SCHEMA;
      EXP
      document_for(repo.schemas.first)
    end

    def subtype_markers(document)
      %w[a b c d e].to_h do |name|
        edge = document["graph"]["edges"]
          .find { |entry| entry["targets"] == ["entity-#{name}"] }
        [name, edge_labels(edge)]
      end
    end

    it "marks each ONEOF branch group once and leaves ANDOR unmarked" do
      document = supertype_document(
        "ONEOF(a, b) ANDOR ONEOF(c, d) ANDOR e",
      )
      expect(subtype_markers(document)).to eq(
        "a" => ["1"], "b" => [], "c" => ["1"], "d" => [], "e" => [],
      )

      plain_andor = supertype_document("a ANDOR b")
      expect(subtype_markers(plain_andor).values).to all(eq([]))

      nested = supertype_document("ONEOF(a, ONEOF(b, c))")
      expect(subtype_markers(nested)).to eq(
        "a" => ["1"], "b" => ["1"], "c" => [], "d" => [], "e" => [],
      )
    end

    it "flattens an AND chain into one branch marker" do
      document = supertype_document("a AND b AND c")
      expect(subtype_markers(document)).to eq(
        "a" => ["&"], "b" => [], "c" => [], "d" => [], "e" => [],
      )

      mixed = supertype_document("ONEOF(a, b) ANDOR (c AND d)")
      expect(subtype_markers(mixed)).to eq(
        "a" => ["1"], "b" => [], "c" => ["&"], "d" => [], "e" => [],
      )
    end

    it "marks rule parameters, constrained attributes, defined types and " \
       "unique aggregates with *" do
      repo = parse_exp(<<~EXP)
        SCHEMA constraints;
        ENTITY sup;
          a : INTEGER;
        END_ENTITY;
        ENTITY sub SUBTYPE OF (sup);
          SELF\\sup.a : INTEGER;
          b : INTEGER;
          c : INTEGER;
          UNIQUE
            ur1 : SELF\\sup.a;
            ur2 : b;
          WHERE
            wr1 : SELF.c > 0;
        END_ENTITY;
        ENTITY free; END_ENTITY;
        RULE check_all FOR (free);
          WHERE wr1 : TRUE;
        END_RULE;
        TYPE constrained = INTEGER;
        WHERE wr1 : SELF > 0;
        END_TYPE;
        TYPE values_type = ARRAY [1:3] OF UNIQUE INTEGER; END_TYPE;
        END_SCHEMA;
      EXP
      document = document_for(repo.schemas.first)
      expect(node_text(node_by_id(document, "entity-free"))).to eq(["*free"])
      expect(edge_labels(edge_by_id(document, "attr-sub-a")))
        .to eq(["(RT) *a"])
      expect(edge_labels(edge_by_id(document, "attr-sub-b"))).to eq(["*b"])
      expect(edge_labels(edge_by_id(document, "attr-sub-c"))).to eq(["*c"])
      expect(node_text(node_by_id(document, "type-constrained")))
        .to eq(["*constrained"])
      expect(edge_labels(edge_by_id(document, "type-values_type-repr")))
        .to eq(["*A[1:3]"])
    end
  end
end
