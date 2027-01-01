# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Expressir::Express::Decomposer do
  def parse_repository(sources)
    Dir.mktmpdir("decompose-src-") do |dir|
      paths = sources.map do |name, source|
        path = File.join(dir, "#{name}.exp")
        File.write(path, source)
        path
      end
      Expressir::Express::Parser.from_files(paths, skip_references: true)
    end
  end

  def schema_of(repository, id)
    repository.schemas.find { |schema| schema.id.casecmp?(id) }
  end

  def flatten(root, repository, longform_name: nil)
    Expressir::Express::Shtolo.new(
      root, repository,
      longform_name: longform_name || root.id,
      native: false
    ).flatten.schema
  end

  let(:sources) do
    {
      "support" => <<~EXP,
        SCHEMA support;
        CONSTANT
          max_len : INTEGER := 10;
        END_CONSTANT;
        TYPE label = STRING; END_TYPE;
        ENTITY base_thing;
          x : INTEGER;
        END_ENTITY;
        FUNCTION helper(n : INTEGER) : INTEGER;
          RETURN (n + 1);
        END_FUNCTION;
        END_SCHEMA;
      EXP
      "root" => <<~EXP,
        SCHEMA root;
        USE FROM support (base_thing);
        REFERENCE FROM support (label, max_len, helper);
        ENTITY child SUBTYPE OF (base_thing);
          name : label;
        WHERE wr1 : LENGTH(name) <= max_len;
        END_ENTITY;
        RULE r FOR (child);
          WHERE ok : helper(1) > 0;
        END_RULE;
        END_SCHEMA;
      EXP
    }
  end

  describe "explicit decomposition plan" do
    it "splits declarations and derives USE FROM / REFERENCE FROM interfaces" do
      repository = parse_repository(sources)
      root = schema_of(repository, "root")
      longform = flatten(root, repository, longform_name: "root_lf")

      result = described_class.new(
        longform,
        plan: {
          "root" => %w[child r],
          "support_x" => %w[base_thing label max_len helper],
        },
      ).decompose

      aggregate_failures do
        expect(result.schemas.map(&:id)).to eq(%w[root support_x])
        expect(result.root_schema.id).to eq("root")
        expect(result.schema.id).to eq("root")
        expect(result.assignments).to eq(
          "root" => %w[child r],
          "support_x" => %w[max_len label base_thing helper],
        )
        expect(result.imports["root"]).to eq(
          [
            {
              "kind" => "USE",
              "schema" => "support_x",
              "items" => [{ "name" => "base_thing", "as" => nil }],
            },
            {
              "kind" => "REFERENCE",
              "schema" => "support_x",
              "items" => [
                { "name" => "helper", "as" => nil },
                { "name" => "label", "as" => nil },
                { "name" => "max_len", "as" => nil },
              ],
            },
          ],
        )
        expect(result.imports["support_x"]).to eq([])

        root_schema, support = result.schemas
        expect(root_schema.entities.map(&:id)).to eq(["child"])
        expect(root_schema.rules.map(&:id)).to eq(["r"])
        expect(root_schema.types).to be_empty
        expect(root_schema.functions).to be_empty
        expect(root_schema.constants).to be_empty

        expect(support.constants.map(&:id)).to eq(["max_len"])
        expect(support.types.map(&:id)).to eq(["label"])
        expect(support.entities.map(&:id)).to eq(["base_thing"])
        expect(support.functions.map(&:id)).to eq(["helper"])

        interfaces = root_schema.interfaces
        use_clause = interfaces.find do |iface|
          iface.kind == Expressir::Model::Declarations::Interface::USE
        end
        reference_clause = interfaces.find do |iface|
          iface.kind == Expressir::Model::Declarations::Interface::REFERENCE
        end
        expect(use_clause.schema.id).to eq("support_x")
        expect(use_clause.items.map { |item| item.ref.id }).to eq(["base_thing"])
        expect(use_clause.items.map(&:id)).to eq([nil])
        expect(reference_clause.schema.id).to eq("support_x")
        expect(reference_clause.items.map { |item| item.ref.id })
          .to eq(%w[helper label max_len])

        child = root_schema.entities.first
        expect(child.subtype_of.map(&:id)).to eq(["base_thing"])
        expect(child.attributes.first.type.id).to eq("label")
        expect(root_schema.rules.first.where_rules.first.expression.to_s)
          .to include("helper")
      end
    end

    it "emits re-parseable multi-schema text and schema_texts" do
      repository = parse_repository(sources)
      root = schema_of(repository, "root")
      longform = flatten(root, repository, longform_name: "root_lf")
      result = described_class.new(
        longform,
        plan: { "root" => %w[child r], "support_x" => %w[base_thing label max_len helper] },
      ).decompose

      aggregate_failures do
        expect(result.schema_texts.keys).to eq(%w[root support_x])
        expect(result.schema_texts["root"]).to include("USE FROM support_x")
        expect(result.schema_texts["root"]).to include("REFERENCE FROM support_x")
        expect(result.text).to include("SCHEMA root;")
        expect(result.text).to include("SCHEMA support_x;")
        reparsed = Expressir::Express::Parser.from_exp(
          result.text, skip_references: true
        )
        expect(reparsed.schemas.map(&:id)).to eq(%w[root support_x])
        reparsed_root = reparsed.schemas.find { |schema| schema.id == "root" }
        expect(reparsed_root.interfaces.map(&:kind)).to eq(%w[USE REFERENCE])
        expect(reparsed_root.entities.map(&:id)).to eq(["child"])
      end
    end

    it "preserves declaration remarks, constants and declaration boundaries" do
      repository = parse_repository(
        "root" => <<~EXP,
          SCHEMA root;
          CONSTANT
            answer : INTEGER := 42;
          END_CONSTANT;
          TYPE label = STRING; END_TYPE;
          ENTITY e;
            name : label;
          END_ENTITY;
          FUNCTION f(n : INTEGER) : INTEGER;
            RETURN (n);
          END_FUNCTION;
          RULE r FOR (e);
            WHERE ok : f(1) > 0;
          END_RULE;
          END_SCHEMA;
        EXP
      )
      longform = flatten(schema_of(repository, "root"), repository,
                         longform_name: "root_lf")
      entity = longform.entities.first
      entity.remarks = ["entity doc"]
      entity.remark_items = [
        Expressir::Model::Declarations::RemarkItem.new(
          id: "note", remarks: ["tagged note"],
        ),
      ]
      type = longform.types.first
      type.remark_items = [
        Expressir::Model::Declarations::RemarkItem.new(
          id: "type_note", remarks: ["type tagged note"],
        ),
      ]

      result = described_class.new(
        longform,
        plan: { "types" => ["label"], "root" => %w[answer e f r] },
      ).decompose

      by_id = result.schemas.to_h { |schema| [schema.id, schema] }
      types_schema = by_id["types"]
      root_schema = by_id["root"]
      aggregate_failures do
        expect(result.schemas.map(&:id)).to eq(%w[root types])
        expect(types_schema.types.first.remark_items.map(&:id))
          .to eq(["type_note"])
        copied = root_schema.entities.first
        expect(copied).not_to equal(entity)
        expect(copied.remarks).to eq(["entity doc"])
        expect(copied.remark_items.map(&:id)).to eq(["note"])
        expect(copied.remark_items.first.remarks).to eq(["tagged note"])
        expect(root_schema.constants.map(&:id)).to eq(["answer"])
        expect(root_schema.functions.map(&:id)).to eq(["f"])
        expect(root_schema.rules.map(&:id)).to eq(["r"])
      end
    end

    it "keeps schema-level metadata on the root schema only" do
      repository = parse_repository(sources)
      longform = flatten(schema_of(repository, "root"), repository,
                         longform_name: "root_lf")
      longform.version = Expressir::Model::Declarations::SchemaVersion.new(
        value: "{ iso standard 10303 part(1) version(1) }",
      )
      longform.header = "longform header"
      longform.remarks = ["schema note"]
      longform.remark_items = [
        Expressir::Model::Declarations::RemarkItem.new(
          id: "schema_note", remarks: ["schema tagged note"],
        ),
      ]

      result = described_class.new(
        longform,
        plan: { "root" => %w[child r], "support_x" => %w[base_thing label max_len helper] },
      ).decompose

      root_schema, support = result.schemas
      aggregate_failures do
        expect(root_schema.version.value)
          .to eq("{ iso standard 10303 part(1) version(1) }")
        expect(root_schema.header).to eq("longform header")
        expect(root_schema.remarks).to eq(["schema note"])
        expect(root_schema.remark_items.map(&:id)).to eq(["schema_note"])
        expect(support.version).to be_nil
        expect(support.header).to be_nil
        expect(support.remarks).to eq([])
        expect(support.remark_items).to eq([])
      end
    end
  end

  describe "subtype constraints" do
    let(:longform_source) do
      <<~EXP
        SCHEMA root_lf;
        ENTITY base_thing;
          x : INTEGER;
        END_ENTITY;
        ENTITY child SUBTYPE OF (base_thing);
          y : INTEGER;
        END_ENTITY;
        SUBTYPE_CONSTRAINT base_sc FOR base_thing;
          ONEOF (child);
        END_SUBTYPE_CONSTRAINT;
        END_SCHEMA;
      EXP
    end

    def parsed_longform
      Expressir::Express::Parser.from_exp(
        longform_source, skip_references: true
      ).schemas.first
    end

    it "co-locates an unassigned SUBTYPE_CONSTRAINT with its entity" do
      longform = parsed_longform
      result = described_class.new(
        longform,
        plan: { "root" => ["child"], "base_x" => ["base_thing"] },
      ).decompose

      by_id = result.schemas.to_h { |schema| [schema.id, schema] }
      aggregate_failures do
        expect(by_id["base_x"].subtype_constraints.map(&:id))
          .to eq(["base_sc"])
        expect(by_id["root"].subtype_constraints).to be_empty
        constraint = by_id["base_x"].subtype_constraints.first
        expect(constraint.applies_to.id).to eq("base_thing")
        reparsed = Expressir::Express::Parser.from_exp(
          result.text, skip_references: true
        )
        parsed_base = reparsed.schemas.find { |schema| schema.id == "base_x" }
        expect(parsed_base.subtype_constraints.map(&:id)).to eq(["base_sc"])
      end
    end

    it "rejects a plan that separates a SUBTYPE_CONSTRAINT from its entity" do
      expect do
        described_class.new(
          parsed_longform,
          plan: {
            "root" => %w[child base_sc],
            "base_x" => ["base_thing"],
          },
        ).decompose
      end.to raise_error(Expressir::Express::Decomposer::Error,
                         /SUBTYPE_CONSTRAINT 'base_sc' must be declared in the same schema/)
    end
  end

  describe "automatic clash recovery" do
    let(:clash_sources) do
      {
        "farming" => <<~EXP,
          SCHEMA farming;
          TYPE label_type = STRING; END_TYPE;
          ENTITY dog;
            name : STRING;
          END_ENTITY;
          ENTITY herder;
            dogs : SET OF dog;
            label : label_type;
          END_ENTITY;
          END_SCHEMA;
        EXP
        "pet_shows" => <<~EXP,
          SCHEMA pet_shows;
          USE FROM farming (label_type);
          ENTITY dog;
            breed : STRING;
          END_ENTITY;
          ENTITY show;
            dogs : SET [1:?] OF dog;
          END_ENTITY;
          END_SCHEMA;
        EXP
        "main" => <<~EXP,
          SCHEMA main;
          USE FROM farming (dog, herder);
          USE FROM pet_shows (dog, show);
          RULE r FOR (herder);
            WHERE ok : SIZEOF(herder.dogs) > 0;
          END_RULE;
          END_SCHEMA;
        EXP
      }
    end

    it "groups munged declarations by prefix, un-munges them and aliases collisions" do
      repository = parse_repository(clash_sources)
      root = schema_of(repository, "main")
      longform = flatten(root, repository, longform_name: "main_lf")
      expect(
        (longform.types + longform.entities).map(&:id),
      ).to include("farming_dot_dog", "pet_shows_dot_dog")

      result = described_class.new(longform).decompose
      by_id = result.schemas.to_h { |schema| [schema.id, schema] }

      aggregate_failures do
        expect(result.schemas.map(&:id)).to eq(%w[main_lf farming pet_shows])
        expect(by_id["farming"].entities.map(&:id)).to eq(["dog"])
        expect(by_id["pet_shows"].entities.map(&:id)).to eq(["dog"])
        expect(by_id["main_lf"].entities.map(&:id)).to eq(%w[herder show])
        expect(by_id["main_lf"].rules.map(&:id)).to eq(["r"])

        expect(result.imports["main_lf"]).to eq(
          [
            {
              "kind" => "USE",
              "schema" => "farming",
              "items" => [{ "name" => "dog", "as" => nil }],
            },
            {
              "kind" => "USE",
              "schema" => "pet_shows",
              "items" => [{ "name" => "dog", "as" => "pet_shows_dot_dog" }],
            },
          ],
        )
        herder = by_id["main_lf"].entities.find { |entity| entity.id == "herder" }
        show = by_id["main_lf"].entities.find { |entity| entity.id == "show" }
        expect(herder.attributes.find { |a| a.id == "dogs" }.type.base_type.id)
          .to eq("dog")
        expect(show.attributes.first.type.base_type.id)
          .to eq("pet_shows_dot_dog")
      end

      reparsed = Expressir::Express::Parser.from_exp(
        result.text, skip_references: true
      )
      reparsed_root = reparsed.schemas.find { |schema| schema.id == "main_lf" }
      equivalence = Expressir::Express::Equivalence.new(
        reparsed, longform, root: reparsed_root
      ).check
      expect(equivalence.differences).to be_empty
    end

    it "handles a clash with a declaration the root schema itself owns" do
      repository = parse_repository(clash_sources)
      root = schema_of(repository, "main")
      longform = flatten(root, repository, longform_name: "main")
      # Add a root-owned clashing entity to the longform.
      longform.entities << Expressir::Model::Declarations::Entity.new(
        id: "main_dot_dog",
        attributes: [
          Expressir::Model::Declarations::Attribute.new(
            id: "tag", type: Expressir::Model::DataTypes::String.new,
          ),
        ],
      )

      result = described_class.new(longform).decompose
      root_schema = result.root_schema
      aggregate_failures do
        expect(root_schema.id).to eq("main")
        expect(root_schema.entities.map(&:id)).to include("dog")
        use_items = root_schema.interfaces.select do |iface|
          iface.kind == Expressir::Model::Declarations::Interface::USE
        end.flat_map(&:items)
        pairs = use_items.map { |item| [item.ref.id, item.id] }
        # The root's own entity dog claims the local name; both imported
        # dog declarations therefore carry their longform id as alias.
        expect(pairs).to contain_exactly(
          %w[dog farming_dot_dog],
          %w[dog pet_shows_dot_dog],
        )
      end
    end

    it "keeps longform names when unmunge is disabled" do
      repository = parse_repository(clash_sources)
      root = schema_of(repository, "main")
      longform = flatten(root, repository, longform_name: "main_lf")

      result = described_class.new(longform, unmunge: false).decompose
      by_id = result.schemas.to_h { |schema| [schema.id, schema] }
      aggregate_failures do
        expect(by_id["farming"].entities.map(&:id)).to eq(["farming_dot_dog"])
        expect(by_id["pet_shows"].entities.map(&:id)).to eq(["pet_shows_dot_dog"])
        use_items = by_id["main_lf"].interfaces.select do |iface|
          iface.kind == Expressir::Model::Declarations::Interface::USE
        end.flat_map(&:items)
        expect(use_items.map { |item| item.ref.id }).to eq(
          %w[farming_dot_dog pet_shows_dot_dog],
        )
        expect(use_items.filter_map(&:id)).to be_empty
      end
    end
  end

  describe "qualified string literals" do
    it "rewrites schema-qualified names to the target schema" do
      repository = parse_repository(
        "support" => <<~EXP,
          SCHEMA support;
          ENTITY base_thing;
            x : INTEGER;
          END_ENTITY;
          END_SCHEMA;
        EXP
        "root" => <<~EXP,
          SCHEMA root;
          USE FROM support (base_thing);
          ENTITY child SUBTYPE OF (base_thing);
            y : INTEGER;
          WHERE wr1 : 'ROOT.CHILD' IN TYPEOF(SELF);
          END_ENTITY;
          END_SCHEMA;
        EXP
      )
      longform = flatten(schema_of(repository, "root"), repository,
                         longform_name: "root_lf")
      expect(longform.entities.find { |e| e.id == "child" }
        .where_rules.first.expression.to_s).to include("'ROOT_LF.CHILD'")

      result = described_class.new(
        longform,
        plan: { "root" => ["child"], "support_x" => ["base_thing"] },
        root_name: "root",
      ).decompose

      root_schema = result.root_schema
      child = root_schema.entities.first
      rendered_expression = Expressir::Express::Formatter.format(
        child.where_rules.first.expression,
      )
      aggregate_failures do
        expect(rendered_expression.downcase).to include("'root.child'")
        reparsed = Expressir::Express::Parser.from_exp(
          result.text, skip_references: true
        )
        equivalence = Expressir::Express::Equivalence.new(
          reparsed, longform,
          root: reparsed.schemas.find { |schema| schema.id == "root" }
        ).check
        expect(equivalence.differences).to be_empty
      end
    end
  end

  describe "plan validation" do
    it "rejects a non-Hash plan, unknown declarations and duplicate assignments" do
      repository = parse_repository(sources)
      longform = flatten(schema_of(repository, "root"), repository,
                         longform_name: "root_lf")

      aggregate_failures do
        expect { described_class.new(longform, plan: []).decompose }
          .to raise_error(Expressir::Express::Decomposer::Error, /must be a Hash/)
        expect do
          described_class.new(longform, plan: { "root" => ["ghost"] }).decompose
        end.to raise_error(Expressir::Express::Decomposer::Error,
                           /unknown declaration 'ghost'/)
        expect do
          described_class.new(
            longform,
            plan: { "root" => ["child"], "other" => ["child"] },
          ).decompose
        end.to raise_error(Expressir::Express::Decomposer::Error,
                           /assigned more than once/)
      end
    end

    it "accepts the wrapped plan form with root and unmunge settings" do
      repository = parse_repository(sources)
      longform = flatten(schema_of(repository, "root"), repository,
                         longform_name: "root_lf")

      result = described_class.new(
        longform,
        plan: {
          "schemas" => {
            "root" => %w[child r],
            "support_x" => %w[base_thing label max_len helper],
          },
          "root" => "root",
        },
      ).decompose

      expect(result.schemas.map(&:id)).to eq(%w[root support_x])
      expect(result.root_schema.id).to eq("root")
    end
  end
end
