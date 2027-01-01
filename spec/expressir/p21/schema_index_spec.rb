# frozen_string_literal: true

require "spec_helper"
require "expressir"

# Issue #1099: the per-validation SchemaIndex caches entity/type lookups,
# mapped slots, supertype closures, enumeration sets and subtype
# constraints per schema inventory. These examples pin the indexed
# validator and typing to the model-level behavior (identity of results,
# mutation visibility, closure/typing parity) and cover the cache units.
RSpec.describe Expressir::P21::SchemaIndex do
  let(:schema_source) do
    <<~EXP
      SCHEMA index_demo;
      TYPE colour = ENUMERATION OF (red, green, blue); END_TYPE;
      TYPE positive = INTEGER;
      WHERE positive_value : SELF > 0;
      END_TYPE;
      TYPE colour_list = LIST [1:3] OF colour; END_TYPE;
      TYPE picker = SELECT (alpha, beta); END_TYPE;
      ENTITY root ABSTRACT SUPERTYPE OF (ONEOF(alpha, beta));
        label : STRING;
        shade : colour;
      END_ENTITY;
      ENTITY alpha SUBTYPE OF (root);
        count : positive;
        flag : BOOLEAN;
      END_ENTITY;
      ENTITY beta SUBTYPE OF (root);
        items : colour_list;
      END_ENTITY;
      ENTITY gamma SUBTYPE OF (alpha);
        extra : INTEGER;
      END_ENTITY;
      ENTITY derived_test SUBTYPE OF (alpha);
        DERIVE count : INTEGER := 1;
      END_ENTITY;
      ENTITY extender ABSTRACT SUPERTYPE OF (left_child ANDOR right_child);
      END_ENTITY;
      ENTITY left_child SUBTYPE OF (extender);
        value : INTEGER;
      END_ENTITY;
      ENTITY right_child SUBTYPE OF (extender);
        value : INTEGER;
      END_ENTITY;
      SUBTYPE_CONSTRAINT oneof_pair FOR extender;
        ONEOF(left_child, right_child);
      END_SUBTYPE_CONSTRAINT;
      ENTITY holder;
        h : root;
        vals : ARRAY [2:2] OF INTEGER;
        sel : picker;
      END_ENTITY;
      END_SCHEMA;
    EXP
  end

  let(:schema) { Expressir::Express::Parser.from_exp(schema_source).schemas.first }

  let(:clean_body) do
    <<~P21
      #1=ALPHA('a',.RED.,5,.T.);
      #2=BETA('b',.GREEN.,(.RED.,.BLUE.));
      #3=GAMMA(7,.T.,'c',.BLUE.,9);
      #4=DERIVED_TEST(*,.T.,'d',.RED.);
      #5=HOLDER(#1,(1,2),#1);
    P21
  end

  def population_for(body)
    Expressir::P21::Parser.parse(<<~P21)
      ISO-10303-21;
      HEADER;
      FILE_NAME('demo.stp','2026-10-21T00:00:00',('author'),('org'),'pre','source','authorization');
      FILE_SCHEMA(('index_demo'));
      ENDSEC;
      DATA;
      #{body}
      ENDSEC;
      END-ISO-10303-21;
    P21
  end

  def entity(name)
    schema.entities.find { |candidate| candidate.id == name }
  end

  describe "schema inventory lookups" do
    it "finds entities and types case-insensitively and returns nil when absent" do
      index = described_class.new(schema)
      expect(index.find_entity("ALPHA")).to equal(entity("alpha"))
      expect(index.find_entity("missing")).to be_nil
      expect(index.find_type("Colour").id).to eq("colour")
      expect(index.find_type("missing")).to be_nil
    end

    it "resolves short-name aliases only when the alias is given" do
      plain = described_class.new(schema)
      aliased = described_class.new(schema, short_names: { "alp" => "alpha" })
      expect(plain.resolve_entity("ALP")).to be_nil
      expect(aliased.resolve_entity("ALP")).to equal(entity("alpha"))
    end

    it "prefers the direct declaration over a short-name alias" do
      index = described_class.new(schema,
                                  short_names: { "root" => "alpha" })
      expect(index.resolve_entity("ROOT")).to equal(entity("root"))
    end

    it "keeps the first declaration when an id is duplicated" do
      duplicate = Expressir::Express::Parser.from_exp(
        "SCHEMA other; ENTITY alpha; z : INTEGER; END_ENTITY; END_SCHEMA;",
      ).schemas.first.entities.first
      schema.entities << duplicate
      index = described_class.new(schema)
      expect(index.find_entity("alpha")).to equal(entity("alpha"))
      expect(index.find_entity("alpha").attributes.first.id).to eq("count")
    end
  end

  describe "supertype closures and mapped slots" do
    it "matches Entity#supertype_closure for every declaration" do
      index = described_class.new(schema)
      schema.entities.each do |declaration|
        expected = declaration.supertype_closure.map(&:id)
        expect(index.supertype_closure(declaration).map(&:id))
          .to eq(expected), "closure mismatch for #{declaration.id}"
      end
    end

    it "is cycle-safe like the model closure" do
      entity("root").subtype_of <<
        Expressir::Model::References::SimpleReference.new(id: "derived_test")
      index = described_class.new(schema)
      expected = entity("root").supertype_closure.map(&:id)
      expect(expected).to include("derived_test", "alpha")
      expect(index.supertype_closure(entity("root")).map(&:id))
        .to eq(expected)
    end

    it "maps inherited slots in supertype-first order with derived flags" do
      index = described_class.new(schema)
      slots = index.mapped_slots(entity("derived_test"))
      expected = [
        ["count", true],
        ["flag", false],
        ["label", false],
        ["shade", false],
      ]
      expect(slots.map { |attr, derived| [attr.id, derived] }).to eq(expected)
    end

    it "agrees with Validator.mapped_slots on every entity" do
      index = described_class.new(schema)
      schema.entities.each do |declaration|
        expected = Expressir::P21::Validator.mapped_slots(declaration)
          .map { |attr, derived| [attr.id, derived] }
        actual = index.mapped_slots(declaration)
          .map { |attr, derived| [attr.id, derived] }
        expect(actual).to eq(expected), "mapped slots mismatch for #{declaration.id}"
      end
    end

    it "caches enumeration item names for named and non-enum attribute types" do
      index = described_class.new(schema)
      named = entity("root").attributes.find { |a| a.id == "shade" }
      list = entity("beta").attributes.find { |a| a.id == "items" }
      plain = entity("holder").attributes.find { |a| a.id == "vals" }
      expect(index.enumeration_names(named)).to include("red" => true)
      expect(index.enumeration_names(list)).to be_nil
      expect(index.enumeration_names(plain)).to be_nil
    end

    it "indexes subtype constraints by their applies_to entity" do
      index = described_class.new(schema)
      constraints = index.subtype_constraints_for(entity("extender"))
      expect(constraints.map(&:id)).to eq(["oneof_pair"])
      expect(index.subtype_constraints_for(entity("alpha"))).to be_empty
    end
  end

  describe "Typing over a shared index" do
    let(:short_names) { { "alp" => "alpha" } }

    it "types simple and complex records as the model closure" do
      shared = described_class.new(schema, short_names: short_names)
      plain = Expressir::P21::Typing.new(schema, short_names: short_names)
      indexed = Expressir::P21::Typing.new(schema, index: shared)

      records = [
        Expressir::P21::Record.new("gamma", []),
        Expressir::P21::Record.new("ALP", []),
        Expressir::P21::ComplexRecord.new([
                                            Expressir::P21::Record.new("alpha", []),
                                            Expressir::P21::Record.new("beta", []),
                                          ]),
        Expressir::P21::ComplexRecord.new([
                                            Expressir::P21::Record.new("alpha", []),
                                            Expressir::P21::Record.new("beta", []),
                                            Expressir::P21::Record.new("left_child", []),
                                          ]),
      ]
      records.each do |record|
        expect(indexed.of(record).map(&:id)).to eq(plain.of(record).map(&:id))
        expect(indexed.issues(record)).to eq(plain.issues(record))
      end
    end

    it "reports ONEOF exclusivity from subtype constraints" do
      indexed = Expressir::P21::Typing.new(schema,
                                           index: described_class.new(schema))
      record = Expressir::P21::ComplexRecord.new([
                                                   Expressir::P21::Record.new("left_child", [1]),
                                                   Expressir::P21::Record.new("right_child", [2]),
                                                 ])
      expect(indexed.issues(record).join)
        .to include("ONEOF group (9.2.5.2)")
    end
  end

  describe "validator parity" do
    it "produces no findings for the clean population" do
      notes = Expressir::P21::Validator.validate(
        population_for(clean_body), schema
      )
      expect(notes).to be_empty
    end

    it "resolves short-name keywords through the shared index" do
      body = "#1=ALP('a',.RED.,5,.T.);\n"
      notes = Expressir::P21::Validator.validate(
        population_for(body), schema, short_names: { "ALP" => "alpha" }
      )
      expect(notes.filter_map { |note| note.id if note.severity == :error })
        .to be_empty
    end

    it "flags an unrelated complex clique, ONEOF subtype constraint and typed keyword" do
      body = <<~P21
        #1=ALPHA(1,.T.);
        #2=LEFT_CHILD(1);
        #3=(LEFT_CHILD(1)RIGHT_CHILD(2));
        #4=(ALPHA(1,.T.)LEFT_CHILD(1));
        #5=HOLDER(#1,(1,2),NOSUCH(1));
      P21
      notes = Expressir::P21::Validator.validate(population_for(body), schema)
      ids = notes.map(&:id)
      expect(ids).to include(:p21_complex_clique,
                             :check_p21_complex_instantiation,
                             :p21_unknown_typed_keyword)
      oneof = notes.select { |note| note.instance == "#3" }
        .map(&:message).join
      expect(oneof).to include("ONEOF group (9.2.5.2)")
    end

    it "sees schema mutations through a fresh validation pass" do
      population = population_for(
        "#1=ALPHA('a',.RED.,5,.T.);\n#2=NEWCOMER(1);\n",
      )
      expect(Expressir::P21::Validator.validate(population, schema).map(&:id))
        .to include(:p21_unknown_entity)

      newcomer = Expressir::Express::Parser.from_exp(
        "SCHEMA other; ENTITY newcomer; n : INTEGER; END_ENTITY; END_SCHEMA;",
      ).schemas.first.entities.first
      newcomer.parent = schema
      schema.entities << newcomer
      expect(Expressir::P21::Validator.validate(population, schema).map(&:id))
        .not_to include(:p21_unknown_entity)

      alpha = entity("alpha")
      extra = Expressir::Express::Parser.from_exp(
        "SCHEMA other; ENTITY probe; z : INTEGER; END_ENTITY; END_SCHEMA;",
      ).schemas.first.entities.first.attributes.first
      extra.parent = alpha
      alpha.attributes << extra
      expect(Expressir::P21::Validator.validate(population, schema).map(&:id))
        .to include(:p21_arity_mismatch)
    end
  end
end
