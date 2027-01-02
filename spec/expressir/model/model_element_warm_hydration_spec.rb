# frozen_string_literal: true

require "spec_helper"

# Issue #985: the Ruby-side warm-hydration fast paths.
#
# - ModelElement.instantiate: the bulk constructor the core hydrator calls
#   per node must leave the same observable state as lutaml's generic
#   instantiate (values, defaults, using_default? marks, to_hash output,
#   unknown-key errors).
# - ModelTraversal: the cached child-attribute walk must reach exactly
#   the nodes the declared-attribute walk reaches, and the wired walk
#   must set parent pointers like ModelElement#wire_parents.
RSpec.describe Expressir::Model::ModelElement do
  def generic_instantiate(klass, attrs)
    Lutaml::Model::Serialize::Initialization
      .instance_method(:instantiate).bind_call(klass, attrs, nil)
  end

  def parse_fixture(name)
    path = File.expand_path("../../syntax/#{name}", __dir__)
    Expressir::Express::Parser.from_file(path, skip_references: true)
  end

  def assert_same_state(klass, attrs)
    generic = generic_instantiate(klass, attrs.dup)
    fast = klass.instantiate(attrs.dup)
    expect(fast.to_hash).to eq(generic.to_hash)
    klass.attributes(:default).each_key do |attr|
      expect(fast.using_default?(attr))
        .to eq(generic.using_default?(attr)), "using_default?(#{attr})"
    end
  end

  describe "ModelElement.instantiate" do
    it "matches lutaml's generic instantiate for defaults and collections" do
      [
        [Expressir::Model::Declarations::Schema, {}],
        [Expressir::Model::Declarations::Schema,
         { _class: "Expressir::Model::Declarations::Schema", id: "s",
           selected: true }],
        [Expressir::Model::Declarations::DerivedAttribute, { id: "d" }],
        [Expressir::Model::Declarations::Attribute,
         { id: "a", kind: "EXPLICIT" }],
        [Expressir::Model::Expressions::BinaryExpression,
         { operator: "ADDITION" }],
        [Expressir::Model::References::SimpleReference,
         { id: "ref", base_path: "schema.item" }],
        [Expressir::Model::Declarations::Entity,
         { id: "e", abstract: true, subtype_of: [] }],
      ].each do |klass, attrs|
        assert_same_state(klass, attrs)
      end
    end

    it "accepts string keys and explicit nil values like lutaml" do
      klass = Expressir::Model::References::SimpleReference
      assert_same_state(klass,
                        "_class" => "Expressir::Model::References::SimpleReference",
                        "id" => "r", "base_path" => nil)
    end

    it "rejects unknown attributes with lutaml's error" do
      klass = Expressir::Model::References::SimpleReference
      expect { klass.instantiate({ id: "x", bogus: 1 }) }
        .to raise_error(Lutaml::Model::Error, /unknown attribute 'bogus'/)
      expect { generic_instantiate(klass, { id: "x", bogus: 1 }) }
        .to raise_error(Lutaml::Model::Error, /unknown attribute 'bogus'/)
    end

    it "falls back to lutaml for classes with their own constructor" do
      repository = Expressir::Model::Repository.instantiate({})
      expect(repository.files).to eq([])
      expect(repository.schemas).to eq([])
    end

    it "keeps using_default? marks for set, absent, explicit-nil and enum attributes" do
      ref = Expressir::Model::References::SimpleReference.instantiate(
        id: "r", base_path: nil,
      )
      expect(ref.using_default?(:id)).to be(false)
      expect(ref.using_default?(:base_path)).to be(false)
      expect(ref.using_default?(:_class)).to be(true)
      expect(ref.using_default?(:source)).to be(true)
      expect(ref.mutated_after_parse?).to be(false)

      schema = Expressir::Model::Declarations::Schema.instantiate(id: "s")
      expect(schema.using_default?(:id)).to be(false)
      expect(schema.using_default?(:selected)).to be(true)
      expect(schema.using_default?(:entities)).to be(true)

      binary = Expressir::Model::Expressions::BinaryExpression.instantiate(
        operator: "ADDITION",
      )
      expect(binary.operator).to eq("ADDITION")
      expect(binary.using_default?(:operator)).to be(false)
    end

    it "keeps using_default? in step with later mutations" do
      ref = Expressir::Model::References::SimpleReference.instantiate(
        "id" => "r", "base_path" => "s.a",
      )
      expect(ref.using_default?(:base_path)).to be(false)
      ref.base_path = "s.b"
      expect(ref.using_default?(:base_path)).to be(false)
      ref.using_default_for(:base_path)
      expect(ref.using_default?(:base_path)).to be(true)
      ref.value_set_for(:id)
      expect(ref.using_default?(:id)).to be(false)
      ref.values_set_for([:source])
      expect(ref.using_default?(:source)).to be(false)
    end

    it "copies frozen walk-seed using_default marks before writing" do
      klass = Expressir::Model::References::SimpleReference
      skip "allocate_for_walk requires a newer lutaml" unless klass.respond_to?(:allocate_for_walk)

      ref = klass.allocate_for_walk
      ref.using_default_for(:base_path)
      expect(ref.using_default?(:base_path)).to be(true)
      ref.value_set_for(:base_path)
      expect(ref.using_default?(:base_path)).to be(false)
      ref.values_set_for(%i[id source])
      expect(ref.using_default?(:id)).to be(false)
      expect(ref.using_default?(:source)).to be(false)
    end
  end

  describe "ModelTraversal" do
    it "reaches the same nodes and keys as a declared-attribute walk" do
      models = [parse_fixture("derived_attribute.exp")]
      reference = []
      walk = lambda do |node, key|
        reference << [node.class.name, key]
        next unless node.is_a?(described_class)

        node.class.attributes.each_key do |attr|
          next if Expressir::Model::ModelElement::SKIP_ATTRIBUTES.include?(attr)

          value = node.public_send(attr)
          case value
          when Array
            value.each_with_index do |item, index|
              next unless item.is_a?(described_class)

              walk.call(item, "#{key}/#{attr}[#{index}]")
            end
          when described_class
            walk.call(value, "#{key}/#{attr}")
          end
        end
      end
      models.each_with_index { |model, index| walk.call(model, "model[#{index}]") }

      actual = []
      Expressir::Express::ModelTraversal.each_model(models) do |node, key|
        actual << [node.class.name, key]
      end
      expect(actual).to eq(reference)
    end

    it "wires parent pointers in the same pass as the keyed walk" do
      model = parse_fixture("derived_attribute.exp")
      Expressir::Express::ModelTraversal.each_model([model]) do |node, _key|
        node.parent = nil if node.is_a?(described_class)
      end

      keys = []
      Expressir::Express::ModelTraversal.each_model([model], wire_parents: true) do |_node, key|
        keys << key
      end

      schema = model.schemas.first
      expect(schema.parent).to equal(model)
      expect(model.parent).to be_nil
      schema.entities.each do |entity|
        expect(entity.parent).to equal(schema)
        expect(entity.attributes.map(&:parent)).to all(equal(entity))
      end
      expect(keys.first).to eq("model[0]")
    end

    it "yields a non-model root once without descending" do
      yielded = []
      Expressir::Express::ModelTraversal.each_node("plain", "root") do |node, key|
        yielded << [node, key]
      end
      expect(yielded).to eq([["plain", "root"]])

      models_yielded = []
      Expressir::Express::ModelTraversal.each_model(["plain"]) do |node, key|
        models_yielded << [node, key]
      end
      expect(models_yielded).to eq([["plain", "model[0]"]])
    end
  end

  describe "RemarkOverlay" do
    def schema_node
      parse_fixture("derived_attribute.exp").schemas.first
    end

    def entity_node
      schema_node.entities.find { |entity| entity.id == "spherical_point" }
    end

    it "hydrates nested remark values to the same state as the public setter cast" do
      schema_entry = {
        "header" => "HEADER",
        "remarks" => ["schema note"],
        "remark_items" => [
          { "_class" => "Expressir::Model::Declarations::RemarkItem",
            "id" => "__published_in", "remarks" => ["ISO 10303-41"] },
        ],
        "untagged_remarks" => [
          { "text" => "tail", "format" => "tail", "placement" => "inline",
            "region" => "items" },
        ],
      }
      restored_schema = schema_node
      manual_schema = schema_node
      Expressir::Express::RemarkOverlay.apply_entry(restored_schema, schema_entry)
      manual_schema.header = schema_entry["header"]
      manual_schema.remarks = schema_entry["remarks"]
      manual_schema.remark_items = schema_entry["remark_items"]
      manual_schema.untagged_remarks = schema_entry["untagged_remarks"]

      expect(restored_schema.to_hash).to eq(manual_schema.to_hash)
      expect(restored_schema.header).to eq("HEADER")
      expect(restored_schema.remarks).to eq(["schema note"])
      expect(restored_schema.remark_items.first.parent).to equal(restored_schema)
      expect(restored_schema.untagged_remarks.first.text).to eq("tail")

      entity_entry = {
        "informal_propositions" => [
          { "_class" => "Expressir::Model::Declarations::InformalPropositionRule",
            "id" => "__ip1",
            "remark_items" => [
              { "_class" => "Expressir::Model::Declarations::RemarkItem",
                "id" => "__note", "remarks" => ["proposition note"] },
            ] },
        ],
      }
      restored_entity = entity_node
      manual_entity = entity_node
      Expressir::Express::RemarkOverlay.apply_entry(restored_entity, entity_entry)
      manual_entity.informal_propositions = entity_entry["informal_propositions"]

      expect(restored_entity.to_hash).to eq(manual_entity.to_hash)
      proposition = restored_entity.informal_propositions.first
      expect(proposition.parent).to equal(restored_entity)
      expect(proposition.remark_items.first.parent).to equal(proposition)
    end

    it "falls back to the public setter cast for unrecognized shapes" do
      entry = {
        "remark_items" => [
          { "_class" => "Expressir::Model::Declarations::RemarkItem",
            "id" => "__published_in", "unexpected" => "ignored" },
        ],
      }
      restored = schema_node
      manual = schema_node
      Expressir::Express::RemarkOverlay.apply_entry(restored, entry)
      manual.remark_items = entry["remark_items"]

      expect(restored.to_hash).to eq(manual.to_hash)
      expect(restored.remark_items.first.parent).to equal(restored)
    end

    it "keeps the setter cast for a hash naming another _class" do
      entry = {
        "remark_items" => [
          { "_class" => "Expressir::Example::Other",
            "id" => "__other", "remarks" => ["x"] },
        ],
      }
      restored = schema_node
      manual = schema_node
      Expressir::Express::RemarkOverlay.apply_entry(restored, entry)
      manual.remark_items = entry["remark_items"]

      expect(restored.to_hash).to eq(manual.to_hash)
      expect(restored.remark_items.first._class).to eq("Expressir::Example::Other")
    end
  end
end
