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
  end
end
