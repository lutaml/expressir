# frozen_string_literal: true

require "spec_helper"
require "expressir"

RSpec.describe Expressir::Interop::Owl do
  let(:schema) do
    Expressir::Express::Parser
      .from_file(Expressir.root_path.join("spec/fixtures/p21/annex_h_schema.exp"))
      .schemas.first
  end

  let(:turtle) { described_class.new(schema).export }
  let(:document) { Expressir::OwlGate.parse_and_validate(turtle) }

  def parse_schema(source, **options)
    Expressir::Express::Parser.from_exp(source, **options).schemas.first
  end

  def export_schema(schema, **options)
    turtle = described_class.new(schema, **options).export
    [turtle, Expressir::OwlGate.parse_and_validate(turtle)]
  end

  def literal(value, datatype = nil)
    Expressir::Turtle::Literal.new(value, datatype)
  end

  def predicates_for(document, subject)
    document.triples_for(subject).each_with_object(
      Hash.new { |hash, key| hash[key] = [] },
    ) do |(_, predicate, object), map|
      map[predicate] << object
    end
  end

  def render_expression(document, term)
    case term
    when String
      term
    when Expressir::Turtle::BlankNode
      { "owl:unionOf" => "union", "owl:intersectionOf" => "intersection" }
        .each do |predicate, name|
          collection = document.object(term.id, predicate)
          if collection
            items = collection.items.map do |item|
              render_expression(document, item)
            end
            return "#{name}(#{items.join(', ')})"
          end
        end
      complement = document.object(term.id, "owl:complementOf")
      return "complement(#{render_expression(document, complement)})" if complement

      "?"
    else
      term.inspect
    end
  end

  def fixture_path(name)
    Expressir.root_path.join("spec/fixtures/interop/owl", name)
  end

  describe "existing mapping decisions" do
    it "emits the ontology header and prefixes" do
      expect(turtle).to include("@prefix owl:")
      expect(turtle).to include(
        "<https://expressir.org/owl/example_geometry#> a owl:Ontology",
      )
    end

    it "maps entities to classes and supertypes to subClassOf" do
      expect(turtle).to include("ex:point a owl:Class")
      expect(turtle).to include("rdfs:subClassOf ex:geometry")
      expect(turtle).to include("rdfs:subClassOf ex:point")
    end

    it "maps defined primitive types to rdfs:Datatype" do
      expect(turtle).to include("ex:length_measure a rdfs:Datatype")
      expect(turtle).to include("owl:equivalentClass xsd:double")
    end

    it "maps attributes to properties with domain and range" do
      expect(turtle).to include("ex:x_coordinate a owl:DatatypeProperty")
      expect(turtle).to include("rdfs:domain ex:cartesian_point")
      expect(turtle).to include("rdfs:range ex:length_measure")
      expect(turtle).to include("ex:edge_start a owl:ObjectProperty")
      expect(turtle).to include("rdfs:range ex:vertex")
      expect(turtle).to include("rdfs:range rdf:List")
    end

    it "maps SELECT to a union equivalent class" do
      expect(turtle).to include(
        "owl:unionOf ( ex:edge ex:edge_logical_structure )",
      )
    end

    it "maps enumerations to classes and items to individuals" do
      enum_schema = parse_schema(
        "SCHEMA s; TYPE colour = ENUMERATION OF (red, green); END_TYPE; " \
        "ENTITY e; c : colour; END_ENTITY; END_SCHEMA;",
      )
      output, doc = export_schema(enum_schema)
      expect(output).to include("ex:colour a owl:Class")
      expect(output).to include("ex:red a owl:NamedIndividual, ex:colour .")
      expect(output).to include("ex:c a owl:ObjectProperty")
      expect(doc.include?("ex:red", "a", "owl:NamedIndividual")).to be(true)
    end

    it "honours a caller-supplied base IRI" do
      output, = export_schema(schema, base_iri: "https://example.org/x#")
      expect(output).to include("@prefix ex: <https://example.org/x#> .")
      expect(output).to include("<https://example.org/x#> a owl:Ontology")
    end

    it "stays byte-identical to the legacy output when no new construct is present" do
      legacy_schema = parse_schema(<<~EXP)
        SCHEMA simple;
        TYPE measure = REAL;
        END_TYPE;
        TYPE colour = ENUMERATION OF (red, green);
        END_TYPE;
        TYPE thing_select = SELECT (thing, other);
        END_TYPE;
        ENTITY base;
          name : STRING;
          weight : OPTIONAL measure;
          tone : OPTIONAL colour;
          chosen : thing_select;
        END_ENTITY;
        ENTITY thing SUBTYPE OF (base);
          ref : other;
        END_ENTITY;
        ENTITY other;
        END_ENTITY;
        END_SCHEMA;
      EXP
      expected = <<~TURTLE
        @prefix ex: <https://expressir.org/owl/simple#> .
        @prefix owl: <http://www.w3.org/2002/07/owl#> .
        @prefix rdf: <http://www.w3.org/1999/02/22-rdf-syntax-ns#> .
        @prefix rdfs: <http://www.w3.org/2000/01/rdf-schema#> .
        @prefix xsd: <http://www.w3.org/2001/XMLSchema#> .

        <https://expressir.org/owl/simple#> a owl:Ontology ;
            rdfs:label "simple" .
        ex:measure a rdfs:Datatype ;
            rdfs:label "measure" ;
            owl:equivalentClass xsd:double .
        ex:colour a owl:Class ;
            rdfs:label "colour" .
        ex:red a owl:NamedIndividual, ex:colour .
        ex:green a owl:NamedIndividual, ex:colour .
        ex:thing_select a owl:Class ;
            rdfs:label "thing_select" ;
            owl:equivalentClass [ a owl:Class ; owl:unionOf ( ex:thing ex:other ) ] .
        ex:base a owl:Class ;
            rdfs:label "base" .
        ex:name a owl:DatatypeProperty ;
            rdfs:domain ex:base ;
            rdfs:range xsd:string .
        ex:weight a owl:DatatypeProperty ;
            rdfs:domain ex:base ;
            rdfs:range ex:measure ;
            rdfs:comment "OPTIONAL" .
        ex:tone a owl:ObjectProperty ;
            rdfs:domain ex:base ;
            rdfs:range ex:colour ;
            rdfs:comment "OPTIONAL" .
        ex:chosen a owl:ObjectProperty ;
            rdfs:domain ex:base ;
            rdfs:range ex:thing_select .
        ex:thing a owl:Class ;
            rdfs:label "thing" ;
            rdfs:subClassOf ex:base .
        ex:ref a owl:ObjectProperty ;
            rdfs:domain ex:thing ;
            rdfs:range ex:other .
        ex:other a owl:Class ;
            rdfs:label "other" .
      TURTLE
      output, = export_schema(legacy_schema)
      expect(output).to eq(expected.chomp)
    end
  end

  describe "WHERE and UNIQUE rules" do
    let(:rule_schema) do
      parse_schema(<<~EXP)
        SCHEMA rules;
        ENTITY e;
          code : INTEGER;
          label : STRING;
        UNIQUE
          UR1 : code, label;
        WHERE
          WR1 : code > 0;
          WR2 : LENGTH(label) > 0;
        END_ENTITY;
        END_SCHEMA;
      EXP
    end

    let(:rule_turtle) { described_class.new(rule_schema).export }
    let(:rule_document) { Expressir::OwlGate.parse_and_validate(rule_turtle) }

    it "links WHERE rules from the entity as explicit WhereRule nodes" do
      expect(rule_document.objects("ex:e", "express:whereRule"))
        .to eq(["ex:e_where_WR1", "ex:e_where_WR2"])

      predicates = predicates_for(rule_document, "ex:e_where_WR1")
      expect(predicates["a"])
        .to contain_exactly("express:WhereRule", "owl:NamedIndividual")
      expect(predicates["express:ruleId"]).to eq([literal("WR1")])
      expect(predicates["express:expression"]).to eq([literal("code > 0")])
      expect(predicates["express:source"]).to eq([literal("WR1: code > 0;")])

      second = predicates_for(rule_document, "ex:e_where_WR2")
      expect(second["express:expression"])
        .to eq([literal("LENGTH(label) > 0")])
    end

    it "does not translate WHERE rule bodies into OWL class axioms" do
      expect(rule_document.objects("ex:e", "rdfs:subClassOf")).to eq([])
      expect(rule_turtle).not_to include("owl:Restriction")
    end

    it "exports a UNIQUE rule as an owl:hasKey axiom plus a UniqueRule node" do
      expect(rule_document.objects("ex:e", "express:uniqueRule"))
        .to eq(["ex:e_unique_UR1"])
      key = rule_document.object("ex:e", "owl:hasKey")
      expect(key).to eq(Expressir::Turtle::Collection.new(["ex:code", "ex:label"]))

      predicates = predicates_for(rule_document, "ex:e_unique_UR1")
      expect(predicates["a"])
        .to contain_exactly("express:UniqueRule", "owl:NamedIndividual")
      expect(predicates["express:ruleId"]).to eq([literal("UR1")])
      expect(predicates["express:attribute"]).to eq(["ex:code", "ex:label"])
      expect(predicates["express:expression"]).to eq([literal("code, label")])
      expect(predicates["express:source"]).to eq([literal("UR1: code, label;")])
    end

    it "attaches type WHERE rules to the type class" do
      type_schema = parse_schema(<<~EXP)
        SCHEMA types;
        TYPE positive = INTEGER;
        WHERE
          WR1 : SELF > 0;
        END_TYPE;
        ENTITY e;
          value : positive;
        END_ENTITY;
        END_SCHEMA;
      EXP
      _, doc = export_schema(type_schema)
      expect(doc.objects("ex:positive", "express:whereRule"))
        .to eq(["ex:positive_where_WR1"])
      predicates = predicates_for(doc, "ex:positive_where_WR1")
      expect(predicates["express:ruleId"]).to eq([literal("WR1")])
      expect(predicates["express:expression"]).to eq([literal("SELF > 0")])
    end

    it "exports schema-level RULE declarations with their WHERE rules" do
      global_schema = parse_schema(<<~EXP)
        SCHEMA global_rules;
        ENTITY e;
          x : INTEGER;
        END_ENTITY;
        RULE check_e FOR (e);
        WHERE
          WR1 : SIZEOF(e) >= 0;
        END_RULE;
        END_SCHEMA;
      EXP
      _, doc = export_schema(global_schema)
      expect(doc.objects("https://expressir.org/owl/global_rules#",
                         "express:rule")).to eq(["ex:rule_check_e"])
      predicates = predicates_for(doc, "ex:rule_check_e")
      expect(predicates["a"]).to contain_exactly("express:Rule", "owl:NamedIndividual")
      expect(predicates["express:ruleId"]).to eq([literal("check_e")])
      expect(predicates["express:appliesTo"]).to eq(["ex:e"])
      expect(predicates["express:whereRule"]).to eq(["ex:rule_check_e_where_WR1"])
      expect(predicates["express:source"].first.value).to include("RULE check_e FOR (e);")
      where = predicates_for(doc, "ex:rule_check_e_where_WR1")
      expect(where["express:expression"]).to eq([literal("SIZEOF(e) >= 0")])
    end
  end

  describe "subtype constraints and supertype expressions" do
    it "maps a simple ONEOF supertype expression to owl:disjointUnionOf" do
      subtype_schema = parse_schema(<<~EXP)
        SCHEMA subtypes;
        ENTITY base ABSTRACT SUPERTYPE OF (ONEOF(left, right));
          name : STRING;
        END_ENTITY;
        ENTITY left SUBTYPE OF (base);
        END_ENTITY;
        ENTITY right SUBTYPE OF (base);
        END_ENTITY;
        END_SCHEMA;
      EXP
      _, doc = export_schema(subtype_schema)
      expect(doc.objects("ex:base", "rdfs:comment"))
        .to eq([literal("EXPRESS ABSTRACT SUPERTYPE")])
      expect(doc.objects("ex:base", "express:supertypeExpression"))
        .to eq([literal("ONEOF(left, right)")])
      expect(doc.object("ex:base", "owl:disjointUnionOf"))
        .to eq(Expressir::Turtle::Collection.new(["ex:left", "ex:right"]))
    end

    it "collapses a single-operand ONEOF to a subclass restriction" do
      single_schema = parse_schema(<<~EXP)
        SCHEMA single;
        ENTITY base SUPERTYPE OF (ONEOF(child));
        END_ENTITY;
        ENTITY child SUBTYPE OF (base);
        END_ENTITY;
        END_SCHEMA;
      EXP
      _, doc = export_schema(single_schema)
      expect(doc.objects("ex:base", "rdfs:subClassOf")).to eq(["ex:child"])
      expect(doc.objects("ex:base", "owl:disjointUnionOf")).to eq([])
    end

    it "maps ANDOR and AND expressions to OWL union and intersection expressions" do
      compound_schema = parse_schema(<<~EXP)
        SCHEMA compound;
        ENTITY base SUPERTYPE OF (ONEOF(left, right) ANDOR extra);
        END_ENTITY;
        ENTITY other SUPERTYPE OF (ONEOF(left, right) AND extra);
        END_ENTITY;
        ENTITY left SUBTYPE OF (base, other);
        END_ENTITY;
        ENTITY right SUBTYPE OF (base, other);
        END_ENTITY;
        ENTITY extra SUBTYPE OF (base, other);
        END_ENTITY;
        END_SCHEMA;
      EXP
      _, doc = export_schema(compound_schema)
      base_expr = doc.objects("ex:base", "rdfs:subClassOf").first
      expect(render_expression(doc, base_expr)).to eq(
        "union(intersection(union(ex:left, ex:right), " \
        "complement(intersection(ex:left, ex:right))), ex:extra)",
      )
      other_expr = doc.objects("ex:other", "rdfs:subClassOf").first
      expect(render_expression(doc, other_expr)).to eq(
        "intersection(intersection(union(ex:left, ex:right), " \
        "complement(intersection(ex:left, ex:right))), ex:extra)",
      )
    end

    it "exports SUBTYPE_CONSTRAINT declarations as axioms plus a node" do
      constraint_schema = parse_schema(<<~EXP)
        SCHEMA constraints;
        ENTITY base;
          x : INTEGER;
        END_ENTITY;
        ENTITY left SUBTYPE OF (base);
        END_ENTITY;
        ENTITY right SUBTYPE OF (base);
        END_ENTITY;
        ENTITY other SUBTYPE OF (base);
        END_ENTITY;
        SUBTYPE_CONSTRAINT sc_base FOR base;
          ABSTRACT SUPERTYPE;
          TOTAL_OVER (left, right, other);
          ONEOF (left, right);
        END_SUBTYPE_CONSTRAINT;
        SUBTYPE_CONSTRAINT sc_nested FOR base;
          (left ANDOR right) AND other;
        END_SUBTYPE_CONSTRAINT;
        END_SCHEMA;
      EXP
      _, doc = export_schema(constraint_schema)
      expect(doc.objects("ex:base", "rdfs:comment"))
        .to eq([literal("EXPRESS ABSTRACT SUPERTYPE")])
      expect(doc.objects("ex:base", "express:subtypeConstraint"))
        .to eq(["ex:subtype_constraint_sc_base",
                "ex:subtype_constraint_sc_nested"])

      predicates = predicates_for(doc, "ex:subtype_constraint_sc_base")
      expect(predicates["a"])
        .to contain_exactly("express:SubtypeConstraint", "owl:NamedIndividual")
      expect(predicates["express:ruleId"]).to eq([literal("sc_base")])
      expect(predicates["express:appliesTo"]).to eq(["ex:base"])
      expect(predicates["express:abstract"])
        .to eq([literal("true", "xsd:boolean")])
      expect(predicates["express:totalOver"])
        .to eq(["ex:left", "ex:right", "ex:other"])
      expect(predicates["express:expression"]).to eq([literal("ONEOF(left, right)")])
      expect(predicates["express:source"].first.value)
        .to start_with("SUBTYPE_CONSTRAINT sc_base FOR base;")

      # TOTAL_OVER -> subclass of union; ONEOF -> disjoint union.
      subclass_terms = doc.objects("ex:base", "rdfs:subClassOf")
      expect(subclass_terms.map { |term| render_expression(doc, term) })
        .to include("union(ex:left, ex:right, ex:other)")
      disjoint = doc.objects("ex:base", "owl:disjointUnionOf")
      expect(disjoint).to include(
        Expressir::Turtle::Collection.new(["ex:left", "ex:right"]),
      )

      nested = predicates_for(doc, "ex:subtype_constraint_sc_nested")
      expect(nested["express:expression"])
        .to eq([literal("(left ANDOR right) AND other")])
      expect(subclass_terms.map { |term| render_expression(doc, term) })
        .to include("intersection(union(ex:left, ex:right), ex:other)")
    end

    it "links a constraint with an unresolved entity from the ontology" do
      orphan_schema = parse_schema(<<~EXP)
        SCHEMA orphan;
        ENTITY e;
          x : INTEGER;
        END_ENTITY;
        SUBTYPE_CONSTRAINT sc_missing FOR missing_entity;
          ONEOF (e);
        END_SUBTYPE_CONSTRAINT;
        END_SCHEMA;
      EXP
      _, doc = export_schema(orphan_schema)
      expect(doc.objects("https://expressir.org/owl/orphan#",
                         "express:subtypeConstraint"))
        .to eq(["ex:subtype_constraint_sc_missing"])
      predicates = predicates_for(doc, "ex:subtype_constraint_sc_missing")
      expect(predicates["express:appliesTo"]).to eq(["ex:missing_entity"])
    end
  end

  describe "DERIVED attributes" do
    let(:derived_schema) do
      parse_schema(<<~EXP)
        SCHEMA derived;
        ENTITY base;
          name : STRING;
        END_ENTITY;
        ENTITY e;
          base_ref : base;
          total : INTEGER;
        DERIVE
          display : STRING := name;
          related : base := base_ref;
          items : SET [0:?] OF base := [];
        END_ENTITY;
        END_SCHEMA;
      EXP
    end

    let(:derived_turtle) { described_class.new(derived_schema).export }
    let(:derived_document) { Expressir::OwlGate.parse_and_validate(derived_turtle) }

    it "marks scalar derived attributes as functional properties with the expression" do
      predicates = predicates_for(derived_document, "ex:display")
      expect(predicates["a"])
        .to contain_exactly("owl:DatatypeProperty", "owl:FunctionalProperty")
      expect(predicates["rdfs:domain"]).to eq(["ex:e"])
      expect(predicates["rdfs:range"]).to eq(["xsd:string"])
      expect(predicates["rdfs:comment"]).to eq([literal("EXPRESS DERIVED")])
      expect(predicates["express:expression"]).to eq([literal("name")])

      related = predicates_for(derived_document, "ex:related")
      expect(related["a"])
        .to contain_exactly("owl:ObjectProperty", "owl:FunctionalProperty")
      expect(related["rdfs:range"]).to eq(["ex:base"])
    end

    it "exports aggregate derived attributes without the functional characteristic" do
      predicates = predicates_for(derived_document, "ex:items")
      expect(predicates["a"]).to contain_exactly("owl:ObjectProperty")
      expect(predicates["rdfs:range"]).to eq(["rdf:List"])
      expect(predicates["rdfs:comment"]).to eq([literal("EXPRESS DERIVED")])
      expect(predicates["express:expression"]).to eq([literal("[]")])
      expect(predicates["express:aggregateKind"]).to eq([literal("SET")])
      expect(predicates["express:lowerBound"])
        .to eq([literal("0", "xsd:nonNegativeInteger")])
      expect(predicates["express:upperBound"]).to eq([literal("?")])
      expect(predicates["express:optional"]).to eq([])
    end
  end

  describe "INVERSE attributes" do
    it "maps an exact inverse to owl:inverseOf with the property characteristics" do
      inverse_schema = parse_schema(<<~EXP)
        SCHEMA inverse_attrs;
        ENTITY a;
          b_ref : b;
        END_ENTITY;
        ENTITY b;
        INVERSE
          a_bs : SET [0:?] OF a FOR b_ref;
        END_ENTITY;
        END_SCHEMA;
      EXP
      _, doc = export_schema(inverse_schema)
      forward = predicates_for(doc, "ex:b_ref")
      expect(forward["a"])
        .to contain_exactly("owl:ObjectProperty", "owl:FunctionalProperty")
      expect(forward["rdfs:domain"]).to eq(["ex:a"])
      expect(forward["rdfs:range"]).to eq(["ex:b"])

      inverse = predicates_for(doc, "ex:a_bs")
      expect(inverse["a"]).to contain_exactly(
        "owl:ObjectProperty", "owl:InverseFunctionalProperty"
      )
      expect(inverse["rdfs:domain"]).to eq(["ex:b"])
      expect(inverse["rdfs:range"]).to eq(["ex:a"])
      expect(inverse["owl:inverseOf"]).to eq(["ex:b_ref"])
      expect(inverse["rdfs:comment"]).to eq([literal("EXPRESS INVERSE")])
      expect(inverse["express:forAttribute"]).to eq([literal("b_ref")])
      expect(inverse["express:aggregateKind"]).to eq([literal("SET")])
      expect(inverse["express:lowerBound"])
        .to eq([literal("0", "xsd:nonNegativeInteger")])
      expect(inverse["express:upperBound"]).to eq([literal("?")])
      expect(inverse["express:unique"])
        .to eq([literal("true", "xsd:boolean")])
      expect(inverse["rdfs:subPropertyOf"]).to eq([])
    end

    it "maps a supertype-ranged inverse to a subproperty of the inverse expression" do
      supertype_schema = parse_schema(<<~EXP)
        SCHEMA super_inverse;
        ENTITY base;
          x : INTEGER;
        END_ENTITY;
        ENTITY rel;
          target : base;
        END_ENTITY;
        ENTITY sub SUBTYPE OF (base);
        INVERSE
          rels : SET [0:?] OF rel FOR target;
        END_ENTITY;
        END_SCHEMA;
      EXP
      _, doc = export_schema(supertype_schema)
      inverse = predicates_for(doc, "ex:rels")
      expect(inverse["a"]).to contain_exactly(
        "owl:ObjectProperty", "owl:InverseFunctionalProperty"
      )
      expect(inverse["rdfs:domain"]).to eq(["ex:sub"])
      expect(inverse["rdfs:range"]).to eq(["ex:rel"])
      expression = inverse["rdfs:subPropertyOf"].first
      expect(expression).to be_a(Expressir::Turtle::BlankNode)
      expect(doc.objects(expression.id, "owl:inverseOf")).to eq(["ex:target"])
      expect(inverse["owl:inverseOf"]).to eq([])
      expect(inverse["express:forAttribute"]).to eq([literal("target")])
    end

    it "marks a single-valued inverse as functional and annotates aggregate forward attributes" do
      single_schema = parse_schema(<<~EXP)
        SCHEMA single_inverse;
        ENTITY system;
          components : LIST [1:?] OF component;
        END_ENTITY;
        ENTITY component;
        INVERSE
          owner : system FOR components;
        END_ENTITY;
        END_SCHEMA;
      EXP
      _, doc = export_schema(single_schema)
      inverse = predicates_for(doc, "ex:owner")
      expect(inverse["a"])
        .to contain_exactly("owl:ObjectProperty", "owl:FunctionalProperty")
      expect(inverse["rdfs:domain"]).to eq(["ex:component"])
      expect(inverse["rdfs:range"]).to eq(["ex:system"])
      expect(inverse["express:forAttribute"]).to eq([literal("components")])
      expect(inverse["owl:inverseOf"]).to eq([])
      expect(inverse["rdfs:subPropertyOf"]).to eq([])
      expect(inverse["rdfs:comment"]).to eq([literal("EXPRESS INVERSE")])
    end

    it "keeps an unresolved FOR reference as a documented annotation link" do
      unresolved_schema = parse_schema(<<~EXP)
        SCHEMA unresolved_inverse;
        ENTITY extern_rel;
          external_ref : INTEGER;
        END_ENTITY;
        ENTITY owner;
        INVERSE
          linked : SET [0:?] OF extern_rel FOR external_ref;
        END_ENTITY;
        END_SCHEMA;
      EXP
      _, doc = export_schema(unresolved_schema)
      inverse = predicates_for(doc, "ex:linked")
      expect(inverse["a"]).to contain_exactly("owl:ObjectProperty")
      expect(inverse["rdfs:domain"]).to eq(["ex:owner"])
      expect(inverse["rdfs:range"]).to eq(["ex:extern_rel"])
      expect(inverse["express:forAttribute"]).to eq([literal("external_ref")])
      expect(inverse["owl:inverseOf"]).to eq([])
      expect(inverse["rdfs:subPropertyOf"]).to eq([])
      expect(inverse["rdfs:comment"]).to eq([literal("EXPRESS INVERSE")])
    end

    it "disambiguates colliding derived and inverse attribute IRIs" do
      collision_schema = parse_schema(<<~EXP)
        SCHEMA collisions;
        ENTITY left_entity;
        DERIVE
          label : STRING := 'left';
        END_ENTITY;
        ENTITY right_entity;
        INVERSE
          label : SET [0:?] OF left_entity FOR left_label;
        END_ENTITY;
        ENTITY forward_owner;
          left_label : left_entity;
        END_ENTITY;
        END_SCHEMA;
      EXP
      _, doc = export_schema(collision_schema)
      expect(doc.objects("ex:left_entity_label", "rdfs:comment"))
        .to eq([literal("EXPRESS DERIVED")])
      expect(doc.objects("ex:right_entity_label", "rdfs:comment"))
        .to eq([literal("EXPRESS INVERSE")])
      expect(doc.subjects("a", "owl:ObjectProperty") +
        doc.subjects("a", "owl:DatatypeProperty")).not_to include("ex:label")
    end
  end

  describe "aggregate bounds" do
    let(:aggregate_schema) do
      parse_schema(<<~EXP)
        SCHEMA aggregates;
        TYPE bounded_list = LIST [1:3] OF UNIQUE INTEGER;
        END_TYPE;
        ENTITY e;
          sizes : ARRAY [2:4] OF OPTIONAL UNIQUE REAL;
          tags : LIST [0:?] OF UNIQUE STRING;
          bags : BAG [1:2] OF INTEGER;
          settings : OPTIONAL SET [0:5] OF INTEGER;
          bounded : bounded_list;
        END_ENTITY;
        END_SCHEMA;
      EXP
    end

    let(:aggregate_turtle) { described_class.new(aggregate_schema).export }
    let(:aggregate_document) { Expressir::OwlGate.parse_and_validate(aggregate_turtle) }

    it "encodes ARRAY bounds, uniqueness and element optionality" do
      predicates = predicates_for(aggregate_document, "ex:sizes")
      expect(predicates["express:aggregateKind"]).to eq([literal("ARRAY")])
      expect(predicates["express:lowerBound"])
        .to eq([literal("2", "xsd:nonNegativeInteger")])
      expect(predicates["express:upperBound"])
        .to eq([literal("4", "xsd:nonNegativeInteger")])
      expect(predicates["express:unique"])
        .to eq([literal("true", "xsd:boolean")])
      expect(predicates["express:elementOptional"])
        .to eq([literal("true", "xsd:boolean")])
      expect(predicates["express:optional"])
        .to eq([literal("false", "xsd:boolean")])
      expect(predicates["rdfs:comment"]).to eq([])
    end

    it "encodes LIST bounds with the unbounded upper marker" do
      predicates = predicates_for(aggregate_document, "ex:tags")
      expect(predicates["express:aggregateKind"]).to eq([literal("LIST")])
      expect(predicates["express:lowerBound"])
        .to eq([literal("0", "xsd:nonNegativeInteger")])
      expect(predicates["express:upperBound"]).to eq([literal("?")])
      expect(predicates["express:unique"])
        .to eq([literal("true", "xsd:boolean")])
      expect(predicates["express:elementOptional"]).to eq([])
      expect(predicates["express:optional"])
        .to eq([literal("false", "xsd:boolean")])
    end

    it "encodes BAG bounds and uniqueness" do
      predicates = predicates_for(aggregate_document, "ex:bags")
      expect(predicates["express:aggregateKind"]).to eq([literal("BAG")])
      expect(predicates["express:lowerBound"])
        .to eq([literal("1", "xsd:nonNegativeInteger")])
      expect(predicates["express:upperBound"])
        .to eq([literal("2", "xsd:nonNegativeInteger")])
      expect(predicates["express:unique"])
        .to eq([literal("false", "xsd:boolean")])
      expect(predicates["express:elementOptional"]).to eq([])
    end

    it "encodes OPTIONAL SET bounds and attribute optionality" do
      predicates = predicates_for(aggregate_document, "ex:settings")
      expect(predicates["express:aggregateKind"]).to eq([literal("SET")])
      expect(predicates["express:lowerBound"])
        .to eq([literal("0", "xsd:nonNegativeInteger")])
      expect(predicates["express:upperBound"])
        .to eq([literal("5", "xsd:nonNegativeInteger")])
      expect(predicates["express:unique"])
        .to eq([literal("true", "xsd:boolean")])
      expect(predicates["express:optional"])
        .to eq([literal("true", "xsd:boolean")])
      expect(predicates["rdfs:comment"]).to eq([literal("OPTIONAL")])
    end

    it "annotates aggregate defined types and resolves them on attributes" do
      type_predicates = predicates_for(aggregate_document, "ex:bounded_list")
      expect(type_predicates["express:aggregateKind"]).to eq([literal("LIST")])
      expect(type_predicates["express:lowerBound"])
        .to eq([literal("1", "xsd:nonNegativeInteger")])
      expect(type_predicates["express:upperBound"])
        .to eq([literal("3", "xsd:nonNegativeInteger")])
      expect(type_predicates["express:unique"])
        .to eq([literal("true", "xsd:boolean")])

      attribute = predicates_for(aggregate_document, "ex:bounded")
      expect(attribute["rdfs:range"]).to eq(["ex:bounded_list"])
      expect(attribute["express:aggregateKind"]).to eq([literal("LIST")])
      expect(attribute["express:lowerBound"])
        .to eq([literal("1", "xsd:nonNegativeInteger")])
      expect(attribute["express:upperBound"])
        .to eq([literal("3", "xsd:nonNegativeInteger")])
      expect(attribute["express:unique"])
        .to eq([literal("true", "xsd:boolean")])
      expect(attribute["express:optional"])
        .to eq([literal("false", "xsd:boolean")])
    end
  end

  describe "constructs fixture" do
    let(:fixture_schema) do
      Expressir::Express::Parser
        .from_file(fixture_path("constructs.exp")).schemas.first
    end
    let(:fixture_turtle) { described_class.new(fixture_schema).export }
    let(:fixture_document) { Expressir::OwlGate.parse_and_validate(fixture_turtle) }

    it "passes the deterministic Turtle and OWL gate" do
      expect(fixture_document.subjects("a", "express:WhereRule").size).to be >= 4
      expect(fixture_document.subjects("a", "express:UniqueRule").size).to eq(1)
      expect(fixture_document.subjects("a", "express:SubtypeConstraint").size).to eq(3)
      expect(fixture_document.subjects("a", "express:Rule").size).to eq(1)
    end

    it "covers subtype constraints, derived/inverse attributes and bounds" do
      expect(fixture_document.objects("ex:thing_base", "owl:disjointUnionOf"))
        .to eq([Expressir::Turtle::Collection.new(
          ["ex:thing_child", "ex:thing_leaf"],
        )])
      expect(fixture_document.objects("ex:owned_children", "owl:inverseOf"))
        .to eq(["ex:parent_ref"])
      expect(fixture_document.objects("ex:links", "rdfs:subPropertyOf"))
        .not_to be_empty
      expect(predicates_for(fixture_document, "ex:label")["a"])
        .to contain_exactly("owl:DatatypeProperty", "owl:FunctionalProperty")
      expect(predicates_for(fixture_document, "ex:sizes")
        .fetch("express:aggregateKind")).to eq([literal("ARRAY")])
      expect(predicates_for(fixture_document, "ex:children")
        .fetch("rdfs:comment")).to eq([literal("EXPRESS DERIVED")])
      expect(fixture_document.objects("ex:colour", "express:whereRule"))
        .to eq(["ex:colour_where_WR1"])
      expect(fixture_document.objects("https://expressir.org/owl/owl_constructs#",
                                      "express:rule")).to eq(["ex:rule_global_check"])
    end

    it "is deterministic across repeated exports" do
      expect(described_class.new(fixture_schema).export).to eq(fixture_turtle)
    end

    it "matches the native grammar parse lane" do
      skip "parsanol native grammar not available" unless
        Expressir::Express::Parser.native_available?

      native = Expressir::Express::Parser
        .from_file(fixture_path("constructs.exp"),
                   use_core: false, use_native: true).schemas.first
      expect(described_class.new(native).export).to eq(fixture_turtle)
    end

    it "matches the core parse lane" do
      skip "expressir core extension not compiled" unless
        Expressir::Express::Core::NATIVE_AVAILABLE

      core = Expressir::Express::Parser
        .from_file(fixture_path("constructs.exp"), use_core: true)
        .schemas.first
      expect(described_class.new(core).export).to eq(fixture_turtle)
    end

    it "matches the Ruby grammar parse lane", :ruby_lane do
      ruby_grammar = Expressir::Express::Parser
        .from_file(fixture_path("constructs.exp"),
                   use_core: false, use_native: false).schemas.first
      expect(described_class.new(ruby_grammar).export).to eq(fixture_turtle)
    end
  end

  describe "SRL fixture differential" do
    let(:fixture) { fixture_path("shape_aspect_definition_schema.exp") }
    let(:srl_schema) do
      Expressir::Express::Parser.from_file(fixture).schemas.first
    end
    let(:srl_turtle) { described_class.new(srl_schema).export }
    let(:srl_document) { Expressir::OwlGate.parse_and_validate(srl_turtle) }

    it "exports the SRL schema through the deterministic gate" do
      expect(srl_schema.id).to eq("shape_aspect_definition_schema")
      expect(srl_turtle.bytesize).to be > 40_000
      expect(srl_document.triples.size).to be > 500
      expect(srl_document.prefixes["express"])
        .to eq(described_class::VOCAB_IRI)
    end

    it "mirrors every model rule, subtype constraint and attribute marker" do
      where_total = 0
      derived_total = 0
      inverse_total = 0
      srl_schema.entities.each do |entity|
        term = "ex:#{entity.id}"
        where_rules = Array(entity.where_rules)
        where_total += where_rules.size
        expect(srl_document.objects(term, "express:whereRule").size)
          .to eq(where_rules.size), entity.id
        where_rules.each do |rule|
          expect(srl_document.objects(term, "express:whereRule"))
            .to include("ex:#{entity.id}_where_#{rule.id}")
        end
        unique_rules = Array(entity.unique_rules)
        expect(srl_document.objects(term, "express:uniqueRule").size)
          .to eq(unique_rules.size), entity.id
        expect(srl_document.objects(term, "owl:hasKey").size)
          .to eq(unique_rules.size), entity.id
        Array(entity.attributes).each do |attribute|
          case attribute
          when Expressir::Model::Declarations::DerivedAttribute
            derived_total += 1
          when Expressir::Model::Declarations::InverseAttribute
            inverse_total += 1
          end
        end
      end
      srl_schema.types.each do |type|
        where_rules = Array(type.where_rules)
        where_total += where_rules.size
        expect(srl_document.objects("ex:#{type.id}", "express:whereRule").size)
          .to eq(where_rules.size), type.id
      end
      srl_schema.rules.each do |rule|
        where_rules = Array(rule.where_rules)
        where_total += where_rules.size
        node = "ex:rule_#{rule.id}"
        expect(srl_document.objects("https://expressir.org/owl/" \
                                    "shape_aspect_definition_schema#",
                                    "express:rule")).to include(node)
        expect(srl_document.objects(node, "express:whereRule").size)
          .to eq(where_rules.size), rule.id
      end

      expect(where_total).to be > 0
      expect(srl_document.subjects("a", "express:WhereRule").size)
        .to eq(where_total)
      expect(derived_total).to be > 0
      expect(inverse_total).to be > 0
      expect(srl_document.triples.count do |_, predicate, object|
        predicate == "rdfs:comment" && object == literal("EXPRESS DERIVED")
      end).to eq(derived_total)
      expect(srl_document.triples.count do |_, predicate, object|
        predicate == "rdfs:comment" && object == literal("EXPRESS INVERSE")
      end).to eq(inverse_total)

      srl_schema.subtype_constraints.each do |constraint|
        node = "ex:subtype_constraint_#{constraint.id}"
        expect(srl_document.objects(node, "a"))
          .to contain_exactly("express:SubtypeConstraint", "owl:NamedIndividual")
        expect(srl_document.objects(node, "express:appliesTo"))
          .to eq(["ex:#{constraint.applies_to.id}"])
        expect(srl_document.objects(node, "express:source").first.value)
          .to include("SUBTYPE_CONSTRAINT #{constraint.id}")
      end
    end

    it "covers SRL aggregate bounds, unique keys and disambiguated collisions" do
      constituents = predicates_for(srl_document, "ex:constituents")
      expect(constituents["express:aggregateKind"]).to eq([literal("LIST")])
      expect(constituents["express:lowerBound"])
        .to eq([literal("1", "xsd:nonNegativeInteger")])
      expect(constituents["express:upperBound"])
        .to eq([literal("3", "xsd:nonNegativeInteger")])
      expect(constituents["express:unique"])
        .to eq([literal("true", "xsd:boolean")])

      list_type = predicates_for(srl_document, "ex:common_datum_list")
      expect(list_type["express:aggregateKind"]).to eq([literal("LIST")])
      expect(list_type["express:lowerBound"])
        .to eq([literal("2", "xsd:nonNegativeInteger")])
      expect(list_type["express:upperBound"]).to eq([literal("?")])

      expect(srl_document.objects("ex:datum", "owl:hasKey"))
        .to eq([Expressir::Turtle::Collection.new(
          ["ex:identification", "ex:of_shape"],
        )])
      expect(srl_document.objects("ex:datum_reference_element_owner",
                                  "rdfs:comment"))
        .to eq([literal("EXPRESS DERIVED")])
      expect(srl_document.objects("ex:datum_reference_compartment_owner",
                                  "rdfs:comment"))
        .to eq([literal("EXPRESS INVERSE")])
      property_subjects = srl_document.subjects("a", "owl:ObjectProperty") +
        srl_document.subjects("a", "owl:DatatypeProperty")
      expect(property_subjects).not_to include("ex:owner")
    end

    it "matches across the native grammar and core parse lanes" do
      lanes = {}
      if Expressir::Express::Parser.native_available?
        lanes["native grammar"] = Expressir::Express::Parser.from_file(
          fixture, use_core: false, use_native: true
        ).schemas.first
      end
      if Expressir::Express::Core::NATIVE_AVAILABLE
        lanes["core"] = Expressir::Express::Parser.from_file(
          fixture, use_core: true
        ).schemas.first
      end
      skip "no native grammar or core parse lane available" if lanes.empty?

      lanes.each do |name, lane_schema|
        expect(described_class.new(lane_schema).export)
          .to eq(srl_turtle), name
      end
    end

    it "matches the Ruby grammar parse lane", :ruby_lane do
      ruby_grammar = Expressir::Express::Parser.from_file(
        fixture, use_core: false, use_native: false
      ).schemas.first
      expect(described_class.new(ruby_grammar).export).to eq(srl_turtle)
    end
  end

  if ENV["EXPRESSIR_CONFORMANCE"]
    it "exports every schema in the stepmod resource slice through the gate" do
      stepmod = ENV["STEPMOD_DIR"] ||
        File.expand_path("~/src/mn/iso-10303-stepmod")
      corpus = File.join(stepmod, "data/resources")
      skip "stepmod corpus not present at #{corpus}" unless Dir.exist?(corpus)

      files = Dir[File.join(corpus, "**/*.exp")]
        .select { |file| File.size(file) < 250_000 }
      exported = 0
      with_constructs = Hash.new(0)
      files.each do |path|
        repository = Expressir::Express::Parser.from_file(path)
        Array(repository.schemas).each do |item|
          turtle = described_class.new(item).export
          doc = Expressir::OwlGate.parse_and_validate(turtle)
          exported += 1
          with_constructs[:where] += 1 if doc.subjects("a", "express:WhereRule").any?
          with_constructs[:unique] += 1 if doc.subjects("a", "express:UniqueRule").any?
          with_constructs[:subtype] += 1 if doc.subjects("a", "express:SubtypeConstraint").any?
          with_constructs[:derived] += 1 if doc.triples.any? do |_, p, o|
            p == "rdfs:comment" && o == literal("EXPRESS DERIVED")
          end
          with_constructs[:inverse] += 1 if doc.triples.any? do |_, p, o|
            p == "rdfs:comment" && o == literal("EXPRESS INVERSE")
          end
          with_constructs[:bounds] += 1 if doc.triples.any? do |_, p, _|
            p == "express:aggregateKind"
          end
        end
      rescue Parsanol::ParseFailed,
             Expressir::Express::Error::SchemaParseFailure
        next
      end
      expect(exported).to be > 150
      with_constructs.each do |construct, count|
        expect(count).to be > 0, "no corpus schema exercised #{construct}"
      end
    end
  end
end
