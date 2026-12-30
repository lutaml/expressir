# frozen_string_literal: true

require "spec_helper"
require "moxml"

RSpec.describe Expressir::Interop::UmlXmi do
  let(:schema) do
    Expressir::Express::Parser.from_exp(<<~EXP).schemas.first
      SCHEMA demo;
      TYPE status_select = SELECT (base, person); END_TYPE;
      TYPE color = ENUMERATION OF (red, green); END_TYPE;
      TYPE id_list = SET [1:?] OF INTEGER; END_TYPE;
      ENTITY base
        ABSTRACT SUPERTYPE OF (ONEOF(person));
        id : STRING;
      END_ENTITY;
      ENTITY person
        SUBTYPE OF (base);
        name : OPTIONAL STRING;
        roles : SET [1:?] OF status_select;
        tags : LIST [0:?] OF UNIQUE STRING;
        status : OPTIONAL color;
        DERIVE
          age : INTEGER := 21;
        INVERSE
          org : base FOR person;
      END_ENTITY;
      END_SCHEMA;
    EXP
  end

  let(:xmi) { described_class.new(schema).export }
  let(:document) { Moxml::Context.new.parse(xmi) }
  let(:root) { document.root }
  let(:model) { elements(root, "Model").first }
  let(:packaged) { elements(model, "packagedElement") }

  def local_name(node)
    node.name.to_s.split(":").last
  end

  def attribute_values(node, name)
    node.attributes
      .select { |a| a.name.to_s.split(":").last == name }
      .map(&:value)
  end

  def attribute(node, name)
    attribute_values(node, name).first
  end

  def xmi_type(node)
    attribute_values(node, "type").find { |v| v.to_s.start_with?("uml:") }
  end

  def reference_type(node)
    attribute_values(node, "type").find { |v| !v.to_s.start_with?("uml:") }
  end

  def descendants(node)
    node.children.grep(Moxml::Element).flat_map do |child|
      [child, *descendants(child)]
    end
  end

  def elements(node, name)
    descendants(node).select { |child| local_name(child) == name }
  end

  def by_id(node, id)
    descendants(node).find { |child| attribute(child, "id") == id }
  end

  it "emits an XMI 2.5.1 document with UML 2.5.1 namespaces" do
    expect(xmi).to include('xmlns:xmi="http://www.omg.org/spec/XMI/20131001"')
    expect(xmi).to include('xmlns:uml="http://www.omg.org/spec/UML/20161101"')
    expect(xmi).to include('xmi:version="2.5.1"')
    expect(local_name(root)).to eq("XMI")
    expect(elements(root, "Documentation").length).to eq(1)
    expect(attribute(model, "name")).to eq("demo")
    expect(attribute(model, "id")).to eq("model-demo")
  end

  it "maps entities to UML classes and supertypes to generalizations" do
    person = by_id(model, "entity-person")
    expect(xmi_type(person)).to eq("uml:Class")
    expect(attribute(person, "name")).to eq("person")
    base = by_id(model, "entity-base")
    expect(attribute(base, "isAbstract")).to eq("true")
    expect(attribute(person, "isAbstract")).to be_nil

    generalization = elements(person, "generalization").first
    expect(xmi_type(generalization)).to eq("uml:Generalization")
    expect(attribute(generalization, "general")).to eq("entity-base")
  end

  it "maps enumerations to uml:Enumeration with owned literals" do
    enumeration = by_id(model, "type-color")
    expect(xmi_type(enumeration)).to eq("uml:Enumeration")
    literals = elements(enumeration, "ownedLiteral")
    expect(literals.map { |l| attribute(l, "name") }).to eq(%w[red green])
    expect(literals.map { |l| xmi_type(l) }.uniq)
      .to eq(["uml:EnumerationLiteral"])
  end

  it "maps SELECT to a data type documenting its members and dependencies" do
    select = by_id(model, "type-status_select")
    expect(xmi_type(select)).to eq("uml:DataType")
    comment = elements(select, "ownedComment").first
    expect(attribute(comment, "body")).to eq("SELECT (base, person)")

    dependencies = packaged.select { |e| xmi_type(e) == "uml:Dependency" }
    expect(dependencies.map { |d| attribute(d, "supplier") })
      .to contain_exactly("entity-base", "entity-person")
    expect(dependencies.map { |d| attribute(d, "client") }.uniq)
      .to eq(["type-status_select"])
  end

  it "maps defined types to data types generalizing their underlying type" do
    id_list = by_id(model, "type-id_list")
    expect(xmi_type(id_list)).to eq("uml:DataType")
    comment = elements(id_list, "ownedComment").first
    expect(attribute(comment, "body"))
      .to eq("Underlying type: SET [1:?] OF INTEGER")
  end

  it "maps primitives to uml:PrimitiveType elements for the types in use" do
    primitives = packaged.select { |e| xmi_type(e) == "uml:PrimitiveType" }
    expect(primitives.map { |p| attribute(p, "name") })
      .to contain_exactly("Integer", "String")
    expect(primitives.map { |p| attribute(p, "id") })
      .to contain_exactly("primitive-integer", "primitive-string")
  end

  it "maps explicit attributes with types and multiplicities" do
    person = by_id(model, "entity-person")

    name = by_id(person, "attr-person-name")
    expect(xmi_type(name)).to eq("uml:Property")
    expect(attribute(name, "name")).to eq("name")
    expect(reference_type(name)).to eq("primitive-string")
    expect(attribute(name, "isDerived")).to be_nil
    expect(attribute(elements(name, "lowerValue").first, "value")).to eq("0")
    expect(attribute(elements(name, "upperValue").first, "value")).to eq("1")

    base = by_id(model, "entity-base")
    id = by_id(base, "attr-base-id")
    expect(attribute(elements(id, "lowerValue").first, "value")).to eq("1")
    expect(attribute(elements(id, "upperValue").first, "value")).to eq("1")
  end

  it "maps aggregates with bounds, ordering and uniqueness" do
    person = by_id(model, "entity-person")

    roles = by_id(person, "attr-person-roles")
    expect(reference_type(roles)).to eq("type-status_select")
    expect(attribute(roles, "isOrdered")).to eq("false")
    expect(attribute(roles, "isUnique")).to eq("true")
    expect(attribute(elements(roles, "lowerValue").first, "value")).to eq("1")
    expect(attribute(elements(roles, "upperValue").first, "value")).to eq("*")

    tags = by_id(person, "attr-person-tags")
    expect(reference_type(tags)).to eq("primitive-string")
    expect(attribute(tags, "isOrdered")).to eq("true")
    expect(attribute(tags, "isUnique")).to eq("true")
    expect(attribute(elements(tags, "lowerValue").first, "value")).to eq("0")
    expect(attribute(elements(tags, "upperValue").first, "value")).to eq("*")
  end

  it "maps derived and inverse attributes to derived properties" do
    person = by_id(model, "entity-person")

    age = by_id(person, "attr-person-age")
    expect(attribute(age, "isDerived")).to eq("true")
    expect(attribute(age, "isReadOnly")).to be_nil
    expect(reference_type(age)).to eq("primitive-integer")

    org = by_id(person, "attr-person-org")
    expect(attribute(org, "isDerived")).to eq("true")
    expect(attribute(org, "isReadOnly")).to eq("true")
    expect(reference_type(org)).to eq("entity-base")
  end

  it "exports the Annex H fixture with resolved types" do
    annex = Expressir::Express::Parser
      .from_file(Expressir.root_path.join("spec/fixtures/p21/annex_h_schema.exp"))
      .schemas.first
    output = described_class.new(annex).export
    parsed = Moxml::Context.new.parse(output).root
    classes = elements(parsed, "packagedElement")
      .select { |e| xmi_type(e) == "uml:Class" }
    expect(classes.map { |c| attribute(c, "name") }).to contain_exactly(
      "geometry", "point", "cartesian_point", "topology", "vertex",
      "edge", "edge_logical_structure", "loop", "edge_loop"
    )
    destination = by_id(parsed, "attr-cartesian_point-z_coordinate")
    expect(reference_type(destination)).to eq("type-length_measure")
    expect(attribute(elements(destination, "lowerValue").first, "value"))
      .to eq("0")
    edges = by_id(parsed, "attr-edge_loop-loop_edges")
    expect(attribute(edges, "isOrdered")).to eq("true")
    expect(attribute(edges, "isUnique")).to eq("false")
    expect(attribute(elements(edges, "lowerValue").first, "value")).to eq("1")
    expect(attribute(elements(edges, "upperValue").first, "value")).to eq("*")
  end

  if ENV["EXPRESSIR_CONFORMANCE"]
    it "exports every schema in the stepmod resource slice" do
      stepmod = ENV["STEPMOD_DIR"] ||
        File.expand_path("~/src/mn/iso-10303-stepmod")
      corpus = File.join(stepmod, "data/resources")
      skip "stepmod corpus not present at #{corpus}" unless Dir.exist?(corpus)

      files = Dir[File.join(corpus, "**/*.exp")]
        .select { |file| File.size(file) < 250_000 }
      exported = 0
      files.each do |path|
        repository = Expressir::Express::Parser.from_file(path)
        Array(repository.schemas).each do |item|
          xml = described_class.new(item).export
          expect(xml).to include("<xmi:XMI")
          Moxml::Context.new.parse(xml)
          exported += 1
        end
      rescue Parsanol::ParseFailed, Expressir::Express::Error::SchemaParseFailure
        next
      end
      expect(exported).to be > 200
    end
  end
end
