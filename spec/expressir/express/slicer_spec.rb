# frozen_string_literal: true

require "spec_helper"
require "json"
require "tmpdir"

SLICE_LOCAL_DEMO = <<~EXPRESS
  SCHEMA demo;
  CONSTANT limit : INTEGER := 10; END_CONSTANT;
  TYPE label = STRING; END_TYPE;
  TYPE colour = ENUMERATION OF (red, green); END_TYPE;
  TYPE unused = INTEGER; END_TYPE;
  ENTITY base; id : label; END_ENTITY;
  ENTITY item SUBTYPE OF (base);
    colour : colour;
    UNIQUE u1 : id;
    WHERE WR1 : SIZEOF(QUERY(q <* SELF.id | q = 'x')) <= limit;
  END_ENTITY;
  ENTITY unrelated; x : unused; END_ENTITY;
  FUNCTION check(n : INTEGER) : BOOLEAN;
    RETURN (n <= limit);
  END_FUNCTION;
  RULE item_rule FOR (item);
    WHERE WR1 : check(1);
  END_RULE;
  END_SCHEMA;
EXPRESS

SLICE_EDGE_DEMO = <<~EXPRESS
  SCHEMA order_demo;
  ENTITY thing;
    kind : kind_enum;
  END_ENTITY;
  TYPE kind_enum = ENUMERATION OF (alpha, beta);
  WHERE
    WR1 : kind_enum.alpha <> kind_enum.beta;
  END_TYPE;
  ENTITY other; x : INTEGER; END_ENTITY;
  SUBTYPE_CONSTRAINT sc_thing FOR thing;
    ABSTRACT SUPERTYPE;
    ONEOF(sub_a, sub_b);
  END_SUBTYPE_CONSTRAINT;
  ENTITY sub_a SUBTYPE OF (thing); END_ENTITY;
  ENTITY sub_b SUBTYPE OF (thing); END_ENTITY;
  END_SCHEMA;
EXPRESS

SLICE_TRANSITIVE_DEMO = <<~EXPRESS
  SCHEMA leaf;
  TYPE label = STRING; END_TYPE;
  END_SCHEMA;
  SCHEMA mid;
  USE FROM leaf (label);
  ENTITY mid_thing;
    name : label;
  END_ENTITY;
  END_SCHEMA;
  SCHEMA root;
  USE FROM mid;
  REFERENCE FROM leaf (label);
  ENTITY root_thing;
    child : mid_thing;
    name : label;
  END_ENTITY;
  END_SCHEMA;
EXPRESS

SLICE_ALIAS_CHAIN_DEMO = <<~EXPRESS
  SCHEMA leaf;
  TYPE label = STRING; END_TYPE;
  END_SCHEMA;
  SCHEMA mid;
  USE FROM leaf (label AS tag);
  ENTITY mid_item;
    x : tag;
  END_ENTITY;
  END_SCHEMA;
  SCHEMA root;
  USE FROM mid;
  ENTITY root_item;
    t : tag;
  END_ENTITY;
  END_SCHEMA;
EXPRESS

SLICE_OMITTED_REFERENCE_DEMO = <<~EXPRESS
  SCHEMA lib;
  FUNCTION clamp(v : INTEGER; lo : INTEGER; hi : INTEGER) : INTEGER;
    IF v < lo THEN
      RETURN (lo);
    ELSE
      RETURN (hi);
    END_IF;
  END_FUNCTION;
  PROCEDURE noop(v : INTEGER);
    LOCAL x : INTEGER; END_LOCAL;
    x := v;
  END_PROCEDURE;
  TYPE code = ENUMERATION OF (ok, bad);
  END_TYPE;
  CONSTANT max_n : INTEGER := 5; END_CONSTANT;
  END_SCHEMA;
  SCHEMA consumer;
  REFERENCE FROM lib;
  ENTITY record_item;
    vals : LIST [0:?] OF INTEGER;
  WHERE
    WR1 : SIZEOF(QUERY(q <* vals | q > max_n)) = 0;
  END_ENTITY;
  FUNCTION score(vals : LIST [0:?] OF INTEGER) : INTEGER;
    LOCAL total : INTEGER := 0; i : INTEGER; END_LOCAL;
    REPEAT i := 1 TO SIZEOF(vals);
      total := total + clamp(vals[i], 0, max_n);
    END_REPEAT;
    RETURN (total);
  END_FUNCTION;
  END_SCHEMA;
EXPRESS

SLICE_REDECL_DEMO = <<~EXPRESS
  SCHEMA redecl;
  ENTITY base;
    id : INTEGER;
  END_ENTITY;
  ENTITY sub SUBTYPE OF (base);
    SELF\\base.id : INTEGER;
  END_ENTITY;
  ENTITY parent;
    children : SET [0:?] OF child;
  END_ENTITY;
  ENTITY child;
    p : parent;
  INVERSE
    siblings : SET [0:?] OF child FOR p;
  END_ENTITY;
  END_SCHEMA;
EXPRESS

SLICE_REMARK_DEMO = <<~EXPRESS
  (* demo header *)
  SCHEMA remarks_demo;

  -- schema preamble
  USE FROM lib ( -- why lib
    base AS root_base); -- after items
  REFERENCE FROM lib (helper);

  -- entity remark
  ENTITY thing;
    -- attr remark
    x : root_base; -- attr tail
    count : INTEGER; -- count tail
  WHERE
    WR1 : count > 0; -- where tail
  END_ENTITY;

  ENTITY unused;
    y : STRING;
  END_ENTITY;
  -- trailing schema remark
  END_SCHEMA;

  SCHEMA lib;
  TYPE helper = STRING; END_TYPE;
  ENTITY base;
    name : helper;
  END_ENTITY;
  END_SCHEMA;
EXPRESS

SLICE_TAGGED_DEMO = <<~EXPRESS
  SCHEMA tagged;
  ENTITY e;
    x : INTEGER;
    (*"tagged.e.x" docs for x *)
  END_ENTITY;
  (*"tagged.e" docs for e *)
  END_SCHEMA;
EXPRESS

RSpec.describe Expressir::Express::Slicer do
  def parse_exp(source)
    Expressir::Express::Parser.from_exp(source, skip_references: true)
  end

  def slice_source(source, roots, schema_id: nil, strict: false)
    repository = parse_exp(source)
    root = if schema_id
             repository.schemas.find { |s| s.id == schema_id }
           else
             repository.schemas.first
           end
    described_class.slice(root, repository, roots: roots, strict: strict)
  end

  def slice_repository(repository, schema_id, roots)
    root = repository.schemas.find { |s| s.id == schema_id }
    described_class.slice(root, repository, roots: roots)
  end

  def check_errors(text)
    repository = Expressir::Express::Parser.from_exp(text)
    Expressir::Express::Checker.new(repository).check.errors
  end

  def fixture_path(relative)
    File.expand_path("../../fixtures/#{relative}", __dir__)
  end

  def declaration_pairs(result, schema_id)
    schema = result.manifest["schemas"].find { |s| s["id"] == schema_id }
    schema["declarations"].map { |d| [d["kind"], d["id"]] }
  end

  def interface_pairs(result, schema_id)
    schema = result.manifest["schemas"].find { |s| s["id"] == schema_id }
    schema["interfaces"].map do |iface|
      [iface["kind"], iface["schema"],
       iface["items"].map { |item| [item["name"], item["as"]] }]
    end
  end

  def slice_fixture(relative, roots)
    path = fixture_path(relative)
    repository = Expressir::Express::Parser.from_file(
      path, skip_references: true
    )
    described_class.slice(repository.schemas.first, repository, roots: roots)
  end

  describe "local declaration closure" do
    it "keeps the transitive local dependencies and drops unused declarations" do
      result = slice_source(SLICE_LOCAL_DEMO, ["entity:item"])

      aggregate_failures do
        expect(result.schemas.map(&:id)).to eq(["demo"])
        expect(declaration_pairs(result, "demo")).to eq([
                                                          ["constant", "limit"],
                                                          ["type", "label"],
                                                          ["type", "colour"],
                                                          ["entity", "base"],
                                                          ["entity", "item"],
                                                        ])
        expect(result.express_text).to include("ENTITY item")
        expect(result.express_text).to include("ENTITY base")
        expect(result.express_text).not_to include("unused")
        expect(result.express_text).not_to include("unrelated")
        expect(result.express_text).not_to include("FUNCTION check")
        expect(result.express_text).not_to include("RULE item_rule")
        expect(result.manifest["unresolved"]).to be_empty
        expect(check_errors(result.express_text)).to be_empty
      end
    end

    it "does not mutate the source repository when slicing" do
      repository = parse_exp(SLICE_LOCAL_DEMO)
      root = repository.schemas.first
      entity = root.entities.find { |e| e.id == "item" }
      attribute = entity.attributes.first
      before = [entity.path, attribute.path]

      described_class.slice(root, repository, roots: ["item"])

      aggregate_failures do
        expect(entity.parent).to equal(root)
        expect(attribute.parent).to equal(entity)
        expect([entity.path, attribute.path]).to eq(before)
      end
    end

    it "walks rule FOR clauses, function calls, constants and query bindings" do
      result = slice_source(SLICE_LOCAL_DEMO, ["item_rule"])

      aggregate_failures do
        expect(declaration_pairs(result, "demo")).to eq([
                                                          ["constant", "limit"],
                                                          ["type", "label"],
                                                          ["type", "colour"],
                                                          ["entity", "base"],
                                                          ["entity", "item"],
                                                          ["function", "check"],
                                                          ["rule", "item_rule"],
                                                        ])
        rule = result.manifest["schemas"].first["declarations"]
          .find { |d| d["id"] == "item_rule" }
        dependencies = rule["dependencies"].map do |dep|
          [dep["kind"], dep["id"]]
        end
        expect(dependencies).to contain_exactly(
          %w[entity item], %w[function check]
        )
        expect(check_errors(result.express_text)).to be_empty
      end
    end

    it "includes only a function and the constant it reads" do
      result = slice_source(SLICE_LOCAL_DEMO, ["check"])

      aggregate_failures do
        expect(declaration_pairs(result, "demo")).to eq([
                                                          ["constant", "limit"],
                                                          ["function", "check"],
                                                        ])
        expect(result.express_text).not_to include("ENTITY")
        expect(check_errors(result.express_text)).to be_empty
      end
    end

    it "preserves source declaration order and enum-item where rules" do
      result = slice_source(SLICE_EDGE_DEMO, ["kind_enum"])
      aggregate_failures do
        expect(declaration_pairs(result, "order_demo")).to eq([
                                                                ["type", "kind_enum"],
                                                              ])
        expect(result.manifest["unresolved"]).to be_empty
        expect(check_errors(result.express_text)).to be_empty
      end

      ordered = slice_source(SLICE_EDGE_DEMO, ["thing"])
      aggregate_failures do
        # The source declares the entity before the type; the slice keeps
        # that order instead of the grouped layout.
        expect(ordered.express_text.index("ENTITY thing"))
          .to be < ordered.express_text.index("TYPE kind_enum")
        expect(declaration_pairs(ordered, "order_demo")).to eq([
                                                                 ["entity", "thing"],
                                                                 ["type", "kind_enum"],
                                                               ])
        expect(check_errors(ordered.express_text)).to be_empty
      end
    end

    it "supports subtype constraints as roots and pulls their entities" do
      result = slice_source(SLICE_EDGE_DEMO, ["subtype_constraint:sc_thing"])

      aggregate_failures do
        expect(declaration_pairs(result, "order_demo")).to eq([
                                                                ["entity", "thing"],
                                                                ["type", "kind_enum"],
                                                                ["subtype_constraint", "sc_thing"],
                                                                ["entity", "sub_a"],
                                                                ["entity", "sub_b"],
                                                              ])
        expect(result.express_text).to include("SUBTYPE_CONSTRAINT sc_thing")
        expect(check_errors(result.express_text)).to be_empty
      end
    end

    it "follows supertypes, SELF redeclarations and inverse targets" do
      sub = slice_source(SLICE_REDECL_DEMO, ["sub"])
      child = slice_source(SLICE_REDECL_DEMO, ["child"])

      aggregate_failures do
        expect(declaration_pairs(sub, "redecl")).to eq([
                                                         ["entity", "base"],
                                                         ["entity", "sub"],
                                                       ])
        expect(sub.manifest["unresolved"]).to be_empty
        expect(check_errors(sub.express_text)).to be_empty

        expect(declaration_pairs(child, "redecl")).to eq([
                                                           ["entity", "parent"],
                                                           ["entity", "child"],
                                                         ])
        expect(child.manifest["unresolved"]).to be_empty
        expect(check_errors(child.express_text)).to be_empty
      end
    end

    it "handles statement scopes and omitted REFERENCE FROM clauses" do
      score = slice_source(SLICE_OMITTED_REFERENCE_DEMO, ["score"], schema_id: "consumer")
      record = slice_source(SLICE_OMITTED_REFERENCE_DEMO, ["record_item"],
                            schema_id: "consumer")

      aggregate_failures do
        expect(score.schemas.map(&:id)).to eq(%w[consumer lib])
        expect(declaration_pairs(score, "consumer")).to eq([["function", "score"]])
        expect(declaration_pairs(score, "lib")).to eq([
                                                        ["constant", "max_n"],
                                                        ["function", "clamp"],
                                                      ])
        expect(interface_pairs(score, "consumer")).to eq([
                                                           ["REFERENCE", "lib",
                                                            [["clamp", nil], ["max_n", nil]]],
                                                         ])
        expect(score.manifest["unresolved"]).to be_empty
        expect(check_errors(score.express_text)).to be_empty

        expect(declaration_pairs(record, "lib")).to eq([["constant", "max_n"]])
        expect(interface_pairs(record, "consumer")).to eq([
                                                            ["REFERENCE", "lib",
                                                             [["max_n", nil]]],
                                                          ])
        expect(check_errors(record.express_text)).to be_empty
      end
    end
  end

  describe "cross-schema interfaces" do
    let(:example_repository) do
      Expressir::Express::Parser.from_file(
        fixture_path("expressg/j_example1.exp"), skip_references: true
      )
    end

    it "keeps only the interfaces and aliases the roots use" do
      edge = slice_repository(example_repository, "top", ["edge"])
      face = slice_repository(example_repository, "top", ["face"])
      vertex = slice_repository(example_repository, "top", ["vertex"])

      aggregate_failures do
        expect(edge.schemas.map(&:id)).to eq(%w[top geom])
        expect(declaration_pairs(edge, "top")).to eq([
                                                       ["entity", "edge"],
                                                       ["entity", "vertex"],
                                                     ])
        expect(declaration_pairs(edge, "geom")).to eq([
                                                        ["entity", "curve"],
                                                        ["entity", "point"],
                                                      ])
        expect(interface_pairs(edge, "top")).to eq([
                                                     ["USE", "geom",
                                                      [["curve", nil], ["point", "node"]]],
                                                   ])
        expect(edge.express_text).to include("point AS node")
        expect(edge.express_text).not_to include("surface")
        expect(edge.manifest["unresolved"]).to be_empty
        expect(check_errors(edge.express_text)).to be_empty
        expect(
          Expressir::Express::Checker.new(edge.root_schema.parent).check.errors,
        ).to be_empty

        expect(declaration_pairs(face, "top")).to eq([
                                                       ["entity", "face"],
                                                       ["entity", "loop"],
                                                     ])
        expect(declaration_pairs(face, "geom")).to eq([["entity", "surface"]])
        expect(interface_pairs(face, "top")).to eq([
                                                     ["REFERENCE", "geom",
                                                      [["surface", nil]]],
                                                   ])
        expect(face.express_text).not_to include("USE FROM")
        expect(face.express_text).not_to include("curve")
        expect(check_errors(face.express_text)).to be_empty

        expect(declaration_pairs(vertex, "geom")).to eq([["entity", "point"]])
        expect(interface_pairs(vertex, "top")).to eq([
                                                       ["USE", "geom",
                                                        [["point", "node"]]],
                                                     ])
        expect(check_errors(vertex.express_text)).to be_empty
      end
    end

    it "records alias and interface provenance in the dependency manifest" do
      result = slice_repository(example_repository, "top", ["vertex"])
      schema = result.manifest["schemas"].first
      declaration = schema["declarations"].first
      dependency = declaration["dependencies"].first

      aggregate_failures do
        expect(schema["interfaces"].first["items"].first).to include(
          "name" => "point", "as" => "node", "defined_in" => "geom",
        )
        expect(dependency).to include(
          "schema" => "geom", "kind" => "entity", "id" => "point",
          "import_kind" => "USE", "alias" => "node"
        )
        expect(dependency["via"].first).to include(
          "schema" => "top", "kind" => "USE", "target" => "geom",
          "item" => "point", "local_name" => "node"
        )
      end
    end

    it "prefers a direct interface clause over a transitive re-export" do
      result = slice_source(SLICE_TRANSITIVE_DEMO, ["root_thing"], schema_id: "root")

      aggregate_failures do
        expect(result.schemas.map(&:id)).to eq(%w[root leaf mid])
        expect(declaration_pairs(result, "root")).to eq([["entity", "root_thing"]])
        expect(declaration_pairs(result, "mid")).to eq([["entity", "mid_thing"]])
        expect(declaration_pairs(result, "leaf")).to eq([["type", "label"]])
        expect(interface_pairs(result, "root")).to eq([
                                                        ["USE", "mid", [["mid_thing", nil]]],
                                                        ["REFERENCE", "leaf", [["label", nil]]],
                                                      ])
        expect(interface_pairs(result, "mid")).to eq([
                                                       ["USE", "leaf", [["label", nil]]],
                                                     ])
        expect(result.manifest["unresolved"]).to be_empty
        expect(check_errors(result.express_text)).to be_empty
      end
    end

    it "rewrites a transitive re-export direct to the declaring schema, keeping the alias" do
      result = slice_source(SLICE_ALIAS_CHAIN_DEMO, ["root_item"], schema_id: "root")

      aggregate_failures do
        expect(result.schemas.map(&:id)).to eq(%w[root leaf])
        expect(declaration_pairs(result, "root")).to eq([["entity", "root_item"]])
        expect(declaration_pairs(result, "leaf")).to eq([["type", "label"]])
        expect(interface_pairs(result, "root")).to eq([
                                                        ["USE", "leaf", [["label", "tag"]]],
                                                      ])
        item = result.manifest["schemas"].first["interfaces"].first["items"].first
        expect(item["via"]).to eq(%w[mid leaf])
        expect(result.express_text).to include("label AS tag")
        expect(result.express_text).not_to include("mid_item")
        expect(result.manifest["unresolved"]).to be_empty
        expect(check_errors(result.express_text)).to be_empty
      end
    end

    it "resolves the STEPmod module closure from disk" do
      root = fixture_path(
        "oracle/eengine/schemas/stepmod/data/modules/root/arm.exp",
      )
      result = described_class.slice_file(root, roots: ["root_thing"])

      aggregate_failures do
        expect(result.schemas.map(&:id)).to eq(%w[root_arm leaf mid_arm])
        expect(declaration_pairs(result, "root_arm"))
          .to eq([["entity", "root_thing"]])
        expect(declaration_pairs(result, "mid_arm"))
          .to eq([["entity", "mid_thing"]])
        expect(declaration_pairs(result, "leaf")).to eq([["type", "label"]])
        expect(interface_pairs(result, "root_arm"))
          .to eq([["USE", "mid_arm", [["mid_thing", nil]]]])
        expect(interface_pairs(result, "mid_arm"))
          .to eq([["USE", "leaf", [["label", nil]]]])
        expect(result.manifest["missing_schemas"]).to be_empty
        expect(result.manifest["unresolved"]).to be_empty
        expect(check_errors(result.express_text)).to be_empty
      end
    end
  end

  describe "SRL-style multi-schema fixture" do
    let(:mim_path) { fixture_path("slice/srl/measure_with_unit_mim.exp") }
    let(:arm_path) { fixture_path("slice/srl/measure_with_unit_arm.exp") }

    it "slices the MIM module through the ARM and resource schemas" do
      result = described_class.slice_file(
        mim_path, roots: ["entity:mim_measure_with_unit_item"]
      )

      aggregate_failures do
        expect(result.schemas.map(&:id))
          .to eq(%w[measure_with_unit_mim measure_schema measure_with_unit_arm])
        expect(declaration_pairs(result, "measure_with_unit_mim"))
          .to eq([["entity", "mim_measure_with_unit_item"]])
        expect(declaration_pairs(result, "measure_with_unit_arm"))
          .to eq([["entity", "measure_with_unit_item"],
                  ["function", "measure_total"]])
        expect(declaration_pairs(result, "measure_schema"))
          .to eq([["type", "measure_value"],
                  ["type", "accuracy_level"],
                  ["entity", "measure"],
                  ["function", "measure_value_of"]])
        expect(interface_pairs(result, "measure_with_unit_mim")).to eq([
                                                                         ["USE", "measure_with_unit_arm",
                                                                          [["measure_with_unit_item", nil]]],
                                                                         ["REFERENCE", "measure_schema",
                                                                          [["accuracy_level", nil]]],
                                                                         ["USE", "measure_schema",
                                                                          [["measure", "resource_measure"]]],
                                                                       ])
        expect(interface_pairs(result, "measure_with_unit_arm")).to eq([
                                                                         ["USE", "measure_schema",
                                                                          [["measure", "resource_measure"],
                                                                           ["measure_value", nil]]],
                                                                         ["REFERENCE", "measure_schema",
                                                                          [["accuracy_level", nil],
                                                                           ["measure_value_of", nil]]],
                                                                       ])
        text = result.express_text
        expect(text).to include("measure AS resource_measure")
        expect(text).not_to include("unused_resource")
        expect(text).not_to include("unused_arm_item")
        expect(text).not_to include("unused_mim_item")
        expect(text).not_to include("measure_rule")
        expect(text).not_to include("measure_value_select")
        expect(result.manifest["unresolved"]).to be_empty
        expect(result.manifest["missing_schemas"]).to be_empty
        expect(check_errors(text)).to be_empty
      end
    end

    it "drops interface items and declarations unrelated to the root function" do
      result = described_class.slice_file(
        arm_path, roots: ["function:measure_total"]
      )

      aggregate_failures do
        expect(result.schemas.map(&:id))
          .to eq(%w[measure_with_unit_arm measure_schema])
        expect(declaration_pairs(result, "measure_with_unit_arm"))
          .to eq([["function", "measure_total"]])
        expect(declaration_pairs(result, "measure_schema"))
          .to eq([["type", "measure_value"],
                  ["entity", "measure"],
                  ["function", "measure_value_of"]])
        expect(interface_pairs(result, "measure_with_unit_arm")).to eq([
                                                                         ["USE", "measure_schema",
                                                                          [["measure", "resource_measure"],
                                                                           ["measure_value", nil]]],
                                                                         ["REFERENCE", "measure_schema",
                                                                          [["measure_value_of", nil]]],
                                                                       ])
        expect(result.express_text).not_to include("accuracy_level")
        expect(result.express_text).not_to include("measure_with_unit_item")
        expect(check_errors(result.express_text)).to be_empty
      end
    end
  end

  describe "AP242 and IFC schema modules" do
    it "slices the AP242 profile module minimally" do
      item = slice_fixture("profiles/ap242/managed_model_sample.exp",
                           ["representation_item"])
      relationship = slice_fixture(
        "profiles/ap242/managed_model_sample.exp",
        ["product_definition_relationship"],
      )

      aggregate_failures do
        expect(declaration_pairs(item, "managed_model_sample")).to eq([
                                                                        ["type", "label"],
                                                                        ["entity", "representation_item"],
                                                                      ])
        expect(item.express_text).not_to include("product_definition")
        expect(check_errors(item.express_text)).to be_empty

        expect(declaration_pairs(relationship, "managed_model_sample")).to eq([
                                                                                ["type", "label"],
                                                                                ["type", "identifier"],
                                                                                ["entity", "representation_item"],
                                                                                ["entity", "representation"],
                                                                                ["entity", "product"],
                                                                                ["entity", "product_definition"],
                                                                                ["entity", "product_definition_relationship"],
                                                                              ])
        # The subtype product_definition_with_associated_documents is not
        # a dependency of its supertype.
        expect(relationship.express_text)
          .not_to include("product_definition_with_associated_documents")
        expect(relationship.manifest["unresolved"]).to be_empty
        expect(check_errors(relationship.express_text)).to be_empty
      end
    end

    it "slices the IFC profile module minimally" do
      root = slice_fixture("profiles/ifc/ifc_sample.exp", ["ifc_root"])
      wall = slice_fixture("profiles/ifc/ifc_sample.exp", ["ifc_wall"])

      aggregate_failures do
        expect(declaration_pairs(root, "ifc_sample")).to eq([
                                                              ["type", "ifc_identifier"],
                                                              ["entity", "ifc_root"],
                                                            ])
        expect(root.express_text).not_to include("ifc_wall")
        expect(check_errors(root.express_text)).to be_empty

        expect(declaration_pairs(wall, "ifc_sample")).to eq([
                                                              ["type", "ifc_label"],
                                                              ["type", "ifc_identifier"],
                                                              ["type", "ifc_wall_type_enum"],
                                                              ["entity", "ifc_root"],
                                                              ["entity", "ifc_object_definition"],
                                                              ["entity", "ifc_product"],
                                                              ["entity", "ifc_element"],
                                                              ["entity", "ifc_wall"],
                                                            ])
        expect(wall.manifest["unresolved"]).to be_empty
        expect(check_errors(wall.express_text)).to be_empty
      end
    end
  end

  describe "remarks and aliases" do
    it "preserves headers, remarks and interface aliases" do
      result = slice_source(SLICE_REMARK_DEMO, ["thing"], schema_id: "remarks_demo")
      text = result.express_text

      aggregate_failures do
        expect(text).to include("(* demo header *)")
        expect(text).to include("-- schema preamble")
        expect(text).to include("USE FROM lib ( -- why lib")
        expect(text).to include("base AS root_base); -- after items")
        expect(text).to include("-- entity remark")
        expect(text).to include("-- attr remark")
        expect(text).to include("x : root_base; -- attr tail")
        expect(text).to include("count : INTEGER; -- count tail")
        expect(text).to include("WR1: count > 0; -- where tail")
        expect(text).to include("-- trailing schema remark")
        expect(text).not_to include("REFERENCE FROM lib")
        expect(text).not_to include("unused")
        expect(text).to include("SCHEMA lib;")
        expect(check_errors(text)).to be_empty
      end

      reparsed = Expressir::Express::Parser.from_exp(text)
      again = described_class.slice(
        reparsed.schemas.find { |s| s.id == "remarks_demo" },
        reparsed, roots: ["thing"]
      )
      expect(again.express_text).to eq(text)
    end

    it "keeps schema-qualified tagged remark paths across the slice" do
      result = slice_source(SLICE_TAGGED_DEMO, ["e"])
      text = result.express_text

      aggregate_failures do
        expect(text).to include('(*"tagged.e.x" docs for x *)')
        expect(text).to include('(*"tagged.e" docs for e *)')
        expect(check_errors(text)).to be_empty
      end

      reparsed = Expressir::Express::Parser.from_exp(text)
      entity = reparsed.schemas.first.entities.first
      aggregate_failures do
        expect(entity.remarks).to eq(["docs for e"])
        expect(entity.attributes.first.remarks).to eq(["docs for x"])
      end
    end
  end

  describe "selection specs and root validation" do
    let(:example_repository) do
      Expressir::Express::Parser.from_file(
        fixture_path("expressg/j_example1.exp"), skip_references: true
      )
    end

    it "accepts kind maps, kind/name pairs and prefixed strings" do
      from_map = slice_repository(example_repository, "top",
                                  { "entities" => ["face"] })
      from_pair = slice_repository(example_repository, "top",
                                   { kind: "entity", names: ["face"] })
      from_list = slice_repository(example_repository, "top",
                                   { "roots" => ["entity:face"] })
      from_string = slice_repository(example_repository, "top", "face")

      aggregate_failures do
        [from_map, from_pair, from_list, from_string].each do |result|
          expect(result.manifest["roots"]).to eq([
                                                   {
                                                     "schema" => "top",
                                                     "kind" => "entity",
                                                     "id" => "face",
                                                   },
                                                 ])
          expect(result.schemas.map(&:id)).to eq(%w[top geom])
        end
      end
    end

    it "validates a selection spec's schema field" do
      result = slice_repository(example_repository, "top",
                                { "schema" => "top", "roots" => ["face"] })
      expect(result.schemas.map(&:id)).to eq(%w[top geom])

      expect do
        slice_repository(example_repository, "top",
                         { "schema" => "geom", "roots" => ["face"] })
      end.to raise_error(described_class::CrossSchemaRootError,
                         /selection selects schema 'geom'/)
    end

    it "rejects unresolved, cross-schema and wrong-kind roots clearly" do
      expect do
        slice_repository(example_repository, "top", ["nope"])
      end.to raise_error(described_class::UnresolvedRootError,
                         /unresolved root 'nope'.*top.*available:.*face/m)

      expect do
        slice_repository(example_repository, "top", ["geom.point"])
      end.to raise_error(described_class::CrossSchemaRootError,
                         /cross-schema root 'geom\.point'.*--schema geom/)

      expect do
        slice_repository(example_repository, "top", ["point"])
      end.to raise_error(described_class::CrossSchemaRootError,
                         /declared in schema 'geom'/)

      expect do
        slice_repository(example_repository, "top", ["type:face"])
      end.to raise_error(described_class::UnresolvedRootError,
                         /not a type.*found as entity/)

      expect do
        slice_repository(example_repository, "top", ["widget:face"])
      end.to raise_error(described_class::Error, /unknown root kind 'widget'/)

      expect do
        slice_repository(example_repository, "top", [])
      end.to raise_error(described_class::Error, /at least one root/)
    end

    it "reports an ambiguous root name" do
      schema_hash = {
        "_class" => "Expressir::Model::Declarations::Schema",
        "id" => "hand",
        "entities" => [
          { "_class" => "Expressir::Model::Declarations::Entity", "id" => "dup" },
        ],
        "types" => [
          { "_class" => "Expressir::Model::Declarations::Type", "id" => "dup",
            "underlying_type" => {
              "_class" => "Expressir::Model::DataTypes::Integer",
            } },
        ],
      }
      repository = Expressir::Model::ExpFile.from_hash(
        "_class" => "Expressir::Model::ExpFile",
        "schemas" => [schema_hash],
      )
      expect do
        described_class.slice(repository.schemas.first, repository,
                              roots: ["dup"])
      end.to raise_error(described_class::AmbiguousRootError,
                         /ambiguous root 'dup'/)
    end

    it "loads selection specs from YAML and JSON files" do
      Dir.mktmpdir do |dir|
        yaml = File.join(dir, "selection.yml")
        File.write(yaml, "roots:\n  entities:\n    - face\n")
        json = File.join(dir, "selection.json")
        File.write(json, '{"entities": ["face"]}')

        aggregate_failures do
          expect(described_class.selection_from_file(yaml)).to eq(
            "roots" => { "entities" => ["face"] },
          )
          expect(described_class.selection_from_file(json)).to eq(
            "entities" => ["face"],
          )
        end
      end
    end

    it "reports missing interface schemas without failing an unused interface" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "root.exp")
        File.write(path, <<~EXPRESS)
          SCHEMA root;
            USE FROM absent (thing);
            REFERENCE FROM also_absent;
            ENTITY e;
              x : INTEGER;
            END_ENTITY;
          END_SCHEMA;
        EXPRESS
        result = described_class.slice_file(path, roots: ["e"])

        aggregate_failures do
          expect(result.schemas.map(&:id)).to eq(["root"])
          expect(result.manifest["missing_schemas"])
            .to eq(%w[absent also_absent])
          expect(result.manifest["unresolved"]).to be_empty
          expect(result.express_text).not_to include("USE FROM")
          expect(result.express_text).not_to include("REFERENCE FROM")
          expect(check_errors(result.express_text)).to be_empty
        end
      end
    end
  end

  describe "unresolved references" do
    let(:broken_source) do
      <<~EXPRESS
        SCHEMA broken;
        ENTITY e;
          x : missing_type;
        END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    it "reports unresolved references in the manifest" do
      result = slice_source(broken_source, ["e"])
      expect(result.manifest["unresolved"]).to eq([
                                                    {
                                                      "schema" => "broken",
                                                      "declaration" => "e",
                                                      "declaration_kind" => "entity",
                                                      "reference" => "missing_type",
                                                      "context" => "type",
                                                    },
                                                  ])
      expect(result.manifest["stats"]["unresolved"]).to eq(1)
    end

    it "raises in strict mode" do
      expect do
        slice_source(broken_source, ["e"], strict: true)
      end.to raise_error(described_class::UnresolvedReferenceError,
                         /missing_type \(broken\.e\)/)
    end
  end

  describe "manifest, ordering and DIM metadata" do
    let(:example_repository) do
      Expressir::Express::Parser.from_file(
        fixture_path("expressg/j_example1.exp"), skip_references: true
      )
    end

    it "produces a deterministic manifest and ordering independent of root order" do
      first = slice_repository(example_repository, "top", %w[vertex face])
      second = slice_repository(example_repository, "top", %w[face vertex])

      aggregate_failures do
        expect(first.express_text).to eq(second.express_text)
        expect(first.manifest).to eq(second.manifest)
        expect(first.manifest["manifest_version"]).to eq(1)
        expect(first.manifest["root_schema"]).to eq("top")
        expect(first.manifest["roots"]).to eq([
                                                { "schema" => "top", "kind" => "entity",
                                                  "id" => "face" },
                                                { "schema" => "top", "kind" => "entity",
                                                  "id" => "vertex" },
                                              ])
        expect(first.manifest["schemas"].map { |s| [s["id"], s["role"]] })
          .to eq([%w[top root], %w[geom dependency]])
        expect(first.manifest["stats"]).to include(
          "schemas" => 2, "roots" => 2, "unresolved" => 0,
          "missing_schemas" => 0
        )
      end
    end

    it "emits canonical grouped order for hand-built models without declaration_order" do
      schema_hash = {
        "_class" => "Expressir::Model::Declarations::Schema",
        "id" => "hand",
        "entities" => [
          { "_class" => "Expressir::Model::Declarations::Entity",
            "id" => "z_entity",
            "attributes" => [
              { "_class" => "Expressir::Model::Declarations::Attribute",
                "id" => "x", "kind" => "EXPLICIT",
                "type" => {
                  "_class" => "Expressir::Model::References::SimpleReference",
                  "id" => "a_type",
                } },
            ] },
          { "_class" => "Expressir::Model::Declarations::Entity",
            "id" => "a_entity", "attributes" => [] },
        ],
        "types" => [
          { "_class" => "Expressir::Model::Declarations::Type",
            "id" => "a_type",
            "underlying_type" => {
              "_class" => "Expressir::Model::DataTypes::Integer",
            } },
        ],
      }
      repository = Expressir::Model::ExpFile.from_hash(
        "_class" => "Expressir::Model::ExpFile",
        "schemas" => [schema_hash],
      )
      result = described_class.slice(repository.schemas.first, repository,
                                     roots: %w[a_entity z_entity])

      aggregate_failures do
        expect(declaration_pairs(result, "hand")).to eq([
                                                          ["type", "a_type"],
                                                          ["entity", "z_entity"],
                                                          ["entity", "a_entity"],
                                                        ])
        expect(check_errors(result.express_text)).to be_empty
      end
    end

    it "produces a DIM 0.2 schema-level document of the sliced interfaces" do
      result = slice_repository(example_repository, "top", ["edge"])
      dim = result.dim

      aggregate_failures do
        expect(dim["dim"]).to eq("0.2")
        expect(dim["notation"]).to eq("express-g")
        expect(dim.dig("graph", "children").map { |c| c["id"] })
          .to contain_exactly("schema-top", "schema-geom")
        edge = dim.dig("graph", "edges").first
        expect(edge["id"]).to eq("use-top-geom")
        expect(edge["style"]).to eq("association")
        expect(edge["labels"].map { |label| label["text"] })
          .to eq(["curve", "point > node"])
        expect(result.to_h(metadata: "dim")["dim"]).to eq(dim)
        expect(result.to_h["dim"]).to be_nil
      end
    end

    it "exposes per-schema EXPRESS text including headers" do
      result = slice_source(SLICE_REMARK_DEMO, ["thing"], schema_id: "remarks_demo")
      texts = result.schema_texts

      aggregate_failures do
        expect(texts.keys).to eq(%w[remarks_demo lib])
        expect(texts["remarks_demo"]).to start_with("(* demo header *)\nSCHEMA")
        expect(result.express_text).to eq(texts.values.join("\n"))
      end
    end
  end
end
