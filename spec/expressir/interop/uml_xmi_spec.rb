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

  def opaque_body(constraint)
    specification = elements(constraint, "specification").first
    expect(xmi_type(specification)).to eq("uml:OpaqueExpression")
    body = elements(specification, "body").first
    language = elements(specification, "language").first
    [body&.text, language&.text]
  end

  def inventory(xmi_document)
    document_root = xmi_document.root
    packaged_elements = elements(document_root, "packagedElement")
    {
      classes: packaged_elements
        .select { |e| xmi_type(e) == "uml:Class" }
        .map { |e| attribute(e, "id") }.sort,
      enumerations: packaged_elements
        .select { |e| xmi_type(e) == "uml:Enumeration" }
        .map { |e| attribute(e, "id") }.sort,
      datatypes: packaged_elements
        .select { |e| xmi_type(e) == "uml:DataType" }
        .map { |e| attribute(e, "id") }.sort,
      packages: packaged_elements
        .select { |e| xmi_type(e) == "uml:Package" }
        .map { |e| attribute(e, "id") }.sort,
      primitives: packaged_elements
        .select { |e| xmi_type(e) == "uml:PrimitiveType" }
        .map { |e| attribute(e, "id") }.sort,
      operations: elements(document_root, "ownedOperation")
        .map { |e| attribute(e, "id") }.sort,
      parameters: elements(document_root, "ownedParameter")
        .map { |e| attribute(e, "id") }.sort,
      attributes: elements(document_root, "ownedAttribute")
        .map { |e| attribute(e, "id") }.sort,
      constraints: elements(document_root, "ownedRule")
        .map { |e| attribute(e, "id") }.sort,
      package_imports: elements(document_root, "packageImport")
        .map { |e| attribute(e, "id") }.sort,
      element_imports: elements(document_root, "elementImport")
        .map { |e| attribute(e, "id") }.sort,
    }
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

  describe "complete UML/XMI scope (expressir#1090)" do
    let(:complete_schema) do
      Expressir::Express::Parser
        .from_file(Expressir.root_path.join("spec/fixtures/uml_xmi/complete_schema.exp"))
        .schemas.find { |item| item.id == "complete" }
    end
    let(:complete_xmi) { described_class.new(complete_schema).export }
    let(:complete_document) { Moxml::Context.new.parse(complete_xmi) }
    let(:complete_root) { complete_document.root }
    let(:complete_model) { elements(complete_root, "Model").first }

    it "emits a valid, deterministic document with complete model inventory" do
      expect(described_class.validate(complete_xmi)).to eq([])
      first_export = described_class.new(complete_schema).export
      second_export = described_class.new(complete_schema).export
      expect(first_export).to eq(complete_xmi)
      expect(second_export).to eq(complete_xmi)

      ids = descendants(complete_model).filter_map do |node|
        attribute(node, "id")
      end
      expect(ids).to eq(ids.uniq)

      actual = inventory(complete_document)
      expect(actual).to eq(
        classes: %w[
          entity-a entity-b entity-c
          external-shared_schema-shared_entity scope-complete
        ],
        enumerations: %w[type-color],
        datatypes: %w[
          datatype-generic datatype-generic-entity datatype-generic-label-item
          external-other_schema-other_type external-shared_schema-shared_type
          type-generics_select type-positive
        ],
        packages: %w[package-other_schema package-shared_schema],
        primitives: %w[primitive-integer primitive-real primitive-string],
        operations: %w[function-f function-pick procedure-proc rule-rule1],
        parameters: %w[
          parameter-function-f-p parameter-function-f-q
          parameter-function-f-return parameter-function-pick-choice1
          parameter-function-pick-return parameter-procedure-proc-p
          parameter-procedure-proc-q
        ],
        attributes: %w[
          attr-a-d attr-a-g attr-a-ge attr-a-labelled attr-a-ref_other
          attr-a-renamed attr-a-shared attr-a-x attr-b-y attr-c-z
          constant-max_count
        ],
        constraints: %w[
          constraint-derive-a-d constraint-subtype-sc_a constraint-supertypes-a
          constraint-unique-a-ur1 constraint-where-entity-a-wr1
          constraint-where-rule-rule1-wr_rule constraint-where-type-positive-wr_pos
        ],
        package_imports: %w[
          package-import-reference-other_schema
          package-import-use-shared_schema
        ],
        element_imports: %w[
          element-import-reference-other_schema-other_type
          element-import-use-shared_schema-renamed_type
          element-import-use-shared_schema-shared_entity
        ],
      )

      complete_schema.entities.each do |entity|
        expect(ids).to include("entity-#{entity.id}")
      end
      complete_schema.types.each do |type|
        expect(ids).to include("type-#{type.id}")
      end
    end

    it "round-trips the inventory through a fresh XML parse" do
      imported = Moxml::Context.new.parse(complete_xmi)
      expect(inventory(imported)).to eq(inventory(complete_document))
      expect(described_class.validate(complete_xmi)).to eq([])
    end

    it "maps WHERE rules to uml:Constraint with EXPRESS OpaqueExpression bodies" do
      entity_a = by_id(complete_model, "entity-a")
      constraint = by_id(entity_a, "constraint-where-entity-a-wr1")
      expect(xmi_type(constraint)).to eq("uml:Constraint")
      expect(attribute(constraint, "name")).to eq("wr1")
      expect(elements(constraint, "constrainedElement")
        .map { |e| attribute(e, "idref") }).to eq(["entity-a"])
      expect(opaque_body(constraint)).to eq(["x > 0", "EXPRESS"])

      type_positive = by_id(complete_model, "type-positive")
      type_constraint = by_id(type_positive, "constraint-where-type-positive-wr_pos")
      expect(attribute(type_constraint, "name")).to eq("wr_pos")
      expect(elements(type_constraint, "constrainedElement")
        .map { |e| attribute(e, "idref") }).to eq(["type-positive"])
      expect(opaque_body(type_constraint)).to eq(["SELF > 0", "EXPRESS"])
    end

    it "maps UNIQUE rules and derived expressions to constraints" do
      entity_a = by_id(complete_model, "entity-a")
      unique = by_id(entity_a, "constraint-unique-a-ur1")
      expect(attribute(unique, "name")).to eq("ur1")
      expect(elements(unique, "constrainedElement")
        .map { |e| attribute(e, "idref") }).to eq(["entity-a"])
      expect(opaque_body(unique)).to eq(["UNIQUE (x)", "EXPRESS"])

      derived = by_id(entity_a, "constraint-derive-a-d")
      expect(attribute(derived, "name")).to eq("derive-d")
      expect(elements(derived, "constrainedElement")
        .map { |e| attribute(e, "idref") }).to eq(["attr-a-d"])
      expect(opaque_body(derived)).to eq(["d := x * 2", "EXPRESS"])
      expect(attribute(by_id(entity_a, "attr-a-d"), "isDerived")).to eq("true")
    end

    it "maps subtype constraints and SUPERTYPE OF expressions to supertype constraints" do
      entity_a = by_id(complete_model, "entity-a")
      supertypes = by_id(entity_a, "constraint-supertypes-a")
      expect(attribute(supertypes, "name")).to eq("SUPERTYPE OF")
      expect(elements(supertypes, "constrainedElement")
        .map { |e| attribute(e, "idref") }).to eq(["entity-a"])
      expect(opaque_body(supertypes))
        .to eq(["SUPERTYPE OF (ONEOF(b, c))", "EXPRESS"])

      subtype = by_id(entity_a, "constraint-subtype-sc_a")
      expect(attribute(subtype, "name")).to eq("sc_a")
      expect(elements(subtype, "constrainedElement")
        .map { |e| attribute(e, "idref") }).to eq(["entity-a"])
      body, language = opaque_body(subtype)
      expect(body.split("\n")).to eq(%w[
                                       ABSTRACT\ SUPERTYPE;
                                       TOTAL_OVER\ (b,\ c);
                                       ONEOF(b,\ c);
                                     ])
      expect(language).to eq("EXPRESS")

      entity_b = by_id(complete_model, "entity-b")
      expect(elements(entity_b, "generalization").map { |g| attribute(g, "general") })
        .to eq(["entity-a"])
    end

    it "maps GENERIC and GENERIC_ENTITY to data types and preserves labels" do
      expect(attribute(by_id(complete_model, "datatype-generic"), "name"))
        .to eq("GENERIC")
      expect(attribute(by_id(complete_model, "datatype-generic-entity"), "name"))
        .to eq("GENERIC_ENTITY")
      expect(attribute(by_id(complete_model, "datatype-generic-label-item"), "name"))
        .to eq("GENERIC : item")

      entity_a = by_id(complete_model, "entity-a")
      expect(reference_type(by_id(entity_a, "attr-a-g"))).to eq("datatype-generic")
      expect(reference_type(by_id(entity_a, "attr-a-labelled")))
        .to eq("datatype-generic-label-item")
      expect(reference_type(by_id(entity_a, "attr-a-ge")))
        .to eq("datatype-generic-entity")

      select = by_id(complete_model, "type-generics_select")
      expect(attribute(elements(select, "ownedComment").first, "body"))
        .to eq("EXTENSIBLE GENERIC_ENTITY SELECT (a, b)")
      suppliers = elements(select.parent, "packagedElement")
        .select { |e| xmi_type(e) == "uml:Dependency" }
        .map { |e| attribute(e, "supplier") }
      expect(suppliers).to eq(%w[entity-a entity-b])
    end

    it "maps functions, procedures, rules and constants to schema-scope operations" do
      scope = by_id(complete_model, "scope-complete")
      expect(xmi_type(scope)).to eq("uml:Class")
      expect(attribute(scope, "name")).to eq("complete_scope")
      expect(attribute(scope, "isAbstract")).to eq("true")

      function = by_id(scope, "function-f")
      expect(xmi_type(function)).to eq("uml:Operation")
      expect(attribute(function, "name")).to eq("f")
      expect(attribute(function, "isStatic")).to eq("true")
      expect(attribute(function, "isQuery")).to eq("true")
      parameters = elements(function, "ownedParameter")
      expect(parameters.map { |p| attribute(p, "name") }).to eq(["p", "q", nil])
      expect(parameters.map { |p| attribute(p, "direction") })
        .to eq(%w[in in return])
      expect(parameters.map { |p| reference_type(p) })
        .to eq(%w[primitive-integer primitive-real primitive-integer])
      expect(attribute(elements(function, "ownedComment").first, "body"))
        .to include("FUNCTION f", "RETURN (r);")

      pick = by_id(scope, "function-pick")
      pick_parameters = elements(pick, "ownedParameter")
      expect(pick_parameters.map { |p| reference_type(p) })
        .to eq(%w[datatype-generic-label-item datatype-generic-label-item])

      procedure = by_id(scope, "procedure-proc")
      expect(xmi_type(procedure)).to eq("uml:Operation")
      expect(attribute(procedure, "isQuery")).to be_nil
      procedure_parameters = elements(procedure, "ownedParameter")
      directions = procedure_parameters.map do |parameter|
        [attribute(parameter, "name"), attribute(parameter, "direction")]
      end
      expect(directions).to eq([["p", "in"], ["q", "inout"]])
      expect(attribute(elements(procedure, "ownedComment").first, "body"))
        .to include("PROCEDURE proc")

      rule = by_id(scope, "rule-rule1")
      expect(xmi_type(rule)).to eq("uml:Operation")
      expect(attribute(rule, "name")).to eq("rule1")
      expect(attribute(elements(rule, "ownedComment").first, "body"))
        .to include("RULE rule1 FOR (a);")
      rule_constraint = by_id(scope, "constraint-where-rule-rule1-wr_rule")
      expect(attribute(rule_constraint, "name")).to eq("wr_rule")
      expect(elements(rule_constraint, "constrainedElement")
        .map { |e| attribute(e, "idref") }).to eq(["rule-rule1"])
      expect(opaque_body(rule_constraint)).to eq(["SIZEOF(a) > 0", "EXPRESS"])

      constant = by_id(scope, "constant-max_count")
      expect(xmi_type(constant)).to eq("uml:Property")
      expect(attribute(constant, "isReadOnly")).to eq("true")
      expect(attribute(constant, "isStatic")).to eq("true")
      expect(reference_type(constant)).to eq("primitive-integer")
      default = elements(constant, "defaultValue").first
      expect(xmi_type(default)).to eq("uml:OpaqueExpression")
      expect(elements(default, "body").first.text).to eq("10")
      expect(elements(default, "language").first.text).to eq("EXPRESS")
    end

    it "maps cross-schema imports to packages, stubs and package/element imports" do
      shared_package = by_id(complete_model, "package-shared_schema")
      expect(xmi_type(shared_package)).to eq("uml:Package")
      expect(attribute(shared_package, "name")).to eq("shared_schema")

      shared_entity = by_id(shared_package,
                            "external-shared_schema-shared_entity")
      expect(xmi_type(shared_entity)).to eq("uml:Class")
      expect(attribute(shared_entity, "name")).to eq("shared_entity")
      expect(attribute(elements(shared_entity, "ownedComment").first, "body"))
        .to eq("External declaration shared_entity from schema shared_schema")

      shared_type = by_id(shared_package, "external-shared_schema-shared_type")
      expect(xmi_type(shared_type)).to eq("uml:DataType")

      other_type = by_id(complete_model,
                         "external-other_schema-other_type")
      expect(xmi_type(other_type)).to eq("uml:DataType")

      entity_a = by_id(complete_model, "entity-a")
      expect(reference_type(by_id(entity_a, "attr-a-shared")))
        .to eq("external-shared_schema-shared_entity")
      expect(reference_type(by_id(entity_a, "attr-a-renamed")))
        .to eq("external-shared_schema-shared_type")
      expect(reference_type(by_id(entity_a, "attr-a-ref_other")))
        .to eq("external-other_schema-other_type")

      use_import = by_id(complete_model,
                         "package-import-use-shared_schema")
      expect(xmi_type(use_import)).to eq("uml:PackageImport")
      expect(attribute(use_import, "importedPackage"))
        .to eq("package-shared_schema")
      expect(attribute(use_import, "visibility")).to eq("public")

      reference_import = by_id(
        complete_model, "package-import-reference-other_schema"
      )
      expect(attribute(reference_import, "visibility")).to eq("private")

      renamed = by_id(
        complete_model, "element-import-use-shared_schema-renamed_type"
      )
      expect(xmi_type(renamed)).to eq("uml:ElementImport")
      expect(attribute(renamed, "importedElement"))
        .to eq("external-shared_schema-shared_type")
      expect(attribute(renamed, "alias")).to eq("renamed_type")
    end

    it "emits unresolved and implicit-import stubs deterministically" do
      unresolved = Expressir::Express::Parser.from_exp(<<~EXP).schemas.first
        SCHEMA unresolved;
        USE FROM missing_schema (ghost AS spirit);
        ENTITY holder;
          value : spirit;
        END_ENTITY;
        END_SCHEMA;
      EXP
      unresolved_xmi = described_class.new(unresolved).export
      expect(described_class.validate(unresolved_xmi)).to eq([])
      unresolved_model = Moxml::Context.new.parse(unresolved_xmi).root
      stub = by_id(unresolved_model, "external-missing_schema-ghost")
      expect(xmi_type(stub)).to eq("uml:DataType")
      expect(attribute(elements(stub, "ownedComment").first, "body"))
        .to eq("Unresolved external declaration ghost from schema missing_schema")
      import_entry = by_id(
        unresolved_model, "element-import-use-missing_schema-spirit"
      )
      expect(attribute(import_entry, "alias")).to eq("spirit")
      expect(reference_type(by_id(unresolved_model, "attr-holder-value")))
        .to eq("external-missing_schema-ghost")

      implicit = Expressir::Express::Parser.from_exp(<<~EXP).schemas.first
        SCHEMA implicit;
        USE FROM imported_schema;
        ENTITY holder;
          value : imported_type;
        END_ENTITY;
        END_SCHEMA;
        SCHEMA imported_schema;
        TYPE imported_type = INTEGER; END_TYPE;
        END_SCHEMA;
      EXP
      implicit_xmi = described_class.new(implicit).export
      expect(described_class.validate(implicit_xmi)).to eq([])
      implicit_model = Moxml::Context.new.parse(implicit_xmi).root
      expect(xmi_type(by_id(implicit_model,
                            "external-imported_schema-imported_type")))
        .to eq("uml:DataType")
      expect(reference_type(by_id(implicit_model, "attr-holder-value")))
        .to eq("external-imported_schema-imported_type")
      expect(elements(implicit_model, "packageImport").length).to eq(1)
      expect(elements(implicit_model, "elementImport")).to be_empty
    end

    it "sorts declarations and is invariant to top-level source order" do
      first = Expressir::Express::Parser.from_exp(<<~EXP).schemas.first
        SCHEMA sorted;
          TYPE zebra = INTEGER; END_TYPE;
          ENTITY alpha; z : zebra; END_ENTITY;
          ENTITY beta; a : alpha; END_ENTITY;
          FUNCTION zeta(x : INTEGER) : INTEGER; RETURN (x); END_FUNCTION;
          FUNCTION alpha_f(x : INTEGER) : INTEGER; RETURN (x); END_FUNCTION;
        END_SCHEMA;
      EXP
      second = Expressir::Express::Parser.from_exp(<<~EXP).schemas.first
        SCHEMA sorted;
          FUNCTION alpha_f(x : INTEGER) : INTEGER; RETURN (x); END_FUNCTION;
          FUNCTION zeta(x : INTEGER) : INTEGER; RETURN (x); END_FUNCTION;
          ENTITY beta; a : alpha; END_ENTITY;
          ENTITY alpha; z : zebra; END_ENTITY;
          TYPE zebra = INTEGER; END_TYPE;
        END_SCHEMA;
      EXP
      first_xmi = described_class.new(first).export
      expect(described_class.new(second).export).to eq(first_xmi)
      expect(described_class.validate(first_xmi)).to eq([])

      parsed = Moxml::Context.new.parse(first_xmi).root
      packaged_ids = elements(parsed, "packagedElement")
        .map { |e| attribute(e, "id") }
      expect(packaged_ids.grep(/^type-/)).to eq(["type-zebra"])
      expect(packaged_ids.grep(/^entity-/)).to eq(%w[entity-alpha entity-beta])
      operations = elements(parsed, "ownedOperation")
        .map { |e| attribute(e, "id") }
      expect(operations).to eq(%w[function-alpha_f function-zeta])

      complete_packaged = elements(complete_model, "packagedElement")
        .map { |e| attribute(e, "id") }
      expect(complete_packaged.grep(/^type-/))
        .to eq(%w[type-color type-generics_select type-positive])
      expect(complete_packaged.grep(/^package-/))
        .to eq(%w[package-other_schema package-shared_schema])
    end

    it "validates malformed XML, duplicate ids, dangling refs and empty bodies" do
      malformed = described_class.validate("<xmi:XMI")
      expect(malformed).not_to be_empty
      expect(malformed.first).to include("malformed XML")

      duplicate = complete_xmi.sub('xmi:id="entity-b"', 'xmi:id="entity-a"')
      expect(described_class.validate(duplicate))
        .to include("duplicate xmi:id entity-a")

      dangling = complete_xmi.sub('type="primitive-string"',
                                  'type="primitive-missing"')
      expect(described_class.validate(dangling))
        .to include("ownedAttribute attr-b-y references missing xmi:id primitive-missing")

      empty_body = complete_xmi.sub("<body>x &gt; 0</body>", "<body></body>")
      expect(described_class.validate(empty_body))
        .to include("OpaqueExpression constraint-where-entity-a-wr1-specification has no body")
    end
  end

  it "exports a real fixture with functions, procedures, rules and WHERE rules" do
    test_schema = Expressir::Express::Parser
      .from_file(Expressir.root_path.join("spec/fixtures/test_schema.exp"))
      .schemas.first
    output = described_class.new(test_schema).export
    expect(described_class.validate(output)).to eq([])
    parsed = Moxml::Context.new.parse(output).root
    operations = elements(parsed, "ownedOperation")
      .map { |operation| attribute(operation, "id") }
    expect(operations).to contain_exactly(
      "function-test_function", "procedure-test_procedure", "rule-test_rule"
    )
    where_rule = by_id(parsed, "constraint-where-rule-test_rule-WR1")
    expect(attribute(where_rule, "name")).to eq("WR1")
    expect(opaque_body(where_rule)).to eq(["TRUE", "EXPRESS"])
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
      coverage = {
        where: false,
        unique: false,
        derived: false,
        subtype_constraint: false,
        generic: false,
        operations: false,
        imports: false,
      }
      files.each do |path|
        repository = Expressir::Express::Parser.from_file(path)
        Array(repository.schemas).each do |item|
          xml = described_class.new(item).export
          expect(xml).to include("<xmi:XMI")
          expect(described_class.validate(xml)).to eq([])
          exported += 1
          coverage[:where] ||= xml.include?("constraint-where-")
          coverage[:unique] ||= xml.include?("constraint-unique-")
          coverage[:derived] ||= xml.include?("constraint-derive-")
          coverage[:subtype_constraint] ||=
            xml.include?("constraint-subtype-") ||
            xml.include?("constraint-supertypes-")
          coverage[:generic] ||= xml.include?("datatype-generic")
          coverage[:operations] ||= xml.include?('xmi:type="uml:Operation"')
          coverage[:imports] ||= xml.include?("packageImport")
        end
      rescue Parsanol::ParseFailed, Expressir::Express::Error::SchemaParseFailure
        next
      end
      expect(exported).to be > 200
      expect(coverage.values).to all(be(true))
    end
  end
end
