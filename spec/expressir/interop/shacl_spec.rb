# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "json"

RSpec.describe Expressir::Interop::Shacl do
  let(:schema) do
    Expressir::Express::Parser
      .from_file(Expressir.root_path.join("spec/fixtures/p21/annex_h_schema.exp"))
      .schemas.first
  end

  let(:turtle) { described_class.new(schema).export }
  let(:document) { Expressir::Turtle.parse(turtle) }

  def parse_schema(source)
    Expressir::Express::Parser.from_exp(source).schemas.first
  end

  def property_shapes(doc, shape)
    doc.objects(shape, "sh:property").map do |node|
      doc.triples_for(node.id).to_h do |_, predicate, object|
        [predicate, object]
      end
    end
  end

  def property_shape(doc, shape, path)
    property_shapes(doc, shape).find do |property|
      value = property["sh:path"]
      value == path ||
        (value.is_a?(Expressir::Turtle::BlankNode) &&
          doc.objects(value.id, "sh:inversePath").include?(path))
    end
  end

  describe "Turtle shapes graph" do
    it "declares the OWL-aligned prefixes and one NodeShape per entity" do
      expect(document.prefixes["ex"])
        .to eq("https://expressir.org/owl/example_geometry#")
      expect(document.prefixes["sh"]).to eq("http://www.w3.org/ns/shacl#")
      expect(document.prefixes["xsd"]).to eq("http://www.w3.org/2001/XMLSchema#")
      schema.entities.each do |entity|
        shape = "ex:#{entity.id}Shape"
        expect(document.object(shape, "a")).to eq("sh:NodeShape")
        expect(document.objects(shape, "sh:targetClass"))
          .to eq(["ex:#{entity.id}"])
      end
    end

    it "links subtype shapes to their supertype shapes" do
      expect(document.objects("ex:cartesian_pointShape", "sh:node"))
        .to eq(["ex:pointShape"])
      expect(document.objects("ex:pointShape", "sh:node"))
        .to eq(["ex:geometryShape"])
      expect(document.objects("ex:geometryShape", "sh:node")).to eq([])
    end

    it "maps explicit attributes to sh:path with datatype, class and bounds" do
      x_coordinate = property_shape(document, "ex:cartesian_pointShape",
                                    "ex:x_coordinate")
      expect(x_coordinate).to include(
        "sh:datatype" => "xsd:double",
        "sh:minCount" => 1,
        "sh:maxCount" => 1,
      )

      vertex_point = property_shape(document, "ex:vertexShape",
                                    "ex:vertex_point")
      expect(vertex_point).to include(
        "sh:class" => "ex:point",
        "sh:minCount" => 0,
        "sh:maxCount" => 1,
        "rdfs:comment" => Expressir::Turtle::Literal.new("OPTIONAL"),
      )

      edge_start = property_shape(document, "ex:edgeShape", "ex:edge_start")
      expect(edge_start).to include(
        "sh:class" => "ex:vertex",
        "sh:minCount" => 1,
      )
      expect(edge_start["rdfs:comment"]).to be_nil
    end

    it "maps OPTIONAL and aggregate bounds to sh:minCount/sh:maxCount" do
      loop_edges = property_shape(document, "ex:edge_loopShape",
                                  "ex:loop_edges")
      expect(loop_edges["sh:minCount"]).to eq(1)
      expect(loop_edges["sh:maxCount"]).to be_nil

      aggregate = parse_schema(<<~EXP)
        SCHEMA s;
          ENTITY a;
            bounded : SET [2:4] OF INTEGER;
            unbounded : OPTIONAL SET OF STRING;
            array : ARRAY [1:2] OF BOOLEAN;
          END_ENTITY;
        END_SCHEMA;
      EXP
      doc = Expressir::Turtle.parse(described_class.new(aggregate).export)

      bounded = property_shape(doc, "ex:aShape", "ex:bounded")
      expect(bounded).to include("sh:datatype" => "xsd:integer",
                                 "sh:minCount" => 2,
                                 "sh:maxCount" => 4)

      unbounded = property_shape(doc, "ex:aShape", "ex:unbounded")
      expect(unbounded).to include(
        "sh:datatype" => "xsd:string",
        "sh:minCount" => 0,
        "rdfs:comment" => Expressir::Turtle::Literal.new("OPTIONAL"),
      )
      expect(unbounded["sh:maxCount"]).to be_nil

      array = property_shape(doc, "ex:aShape", "ex:array")
      expect(array).to include("sh:datatype" => "xsd:boolean",
                               "sh:minCount" => 1,
                               "sh:maxCount" => 2)
    end

    it "maps enumerations to xsd:string datatype plus sh:in values" do
      enum_schema = parse_schema(<<~EXP)
        SCHEMA s;
          TYPE base = EXTENSIBLE ENUMERATION OF (red, green);
          END_TYPE;
          TYPE extended = ENUMERATION BASED_ON base WITH (blue);
          END_TYPE;
          ENTITY e;
            colour : extended;
          END_ENTITY;
        END_SCHEMA;
      EXP
      doc = Expressir::Turtle.parse(described_class.new(enum_schema).export)
      colour = property_shape(doc, "ex:eShape", "ex:colour")
      expect(colour["sh:datatype"]).to eq("xsd:string")
      values = %w[red green blue].map do |value|
        Expressir::Turtle::Literal.new(value)
      end
      expect(colour["sh:in"])
        .to eq(Expressir::Turtle::Collection.new(values))
    end

    it "resolves defined types to XSD datatypes and aggregate bounds" do
      defined_schema = parse_schema(<<~EXP)
        SCHEMA s;
          TYPE measure = REAL;
          END_TYPE;
          TYPE edges = LIST [1:3] OF INTEGER;
          END_TYPE;
          ENTITY e;
            length : measure;
            values : edges;
          END_ENTITY;
        END_SCHEMA;
      EXP
      doc = Expressir::Turtle.parse(described_class.new(defined_schema).export)

      length = property_shape(doc, "ex:eShape", "ex:length")
      expect(length).to include("sh:datatype" => "xsd:double",
                                "sh:minCount" => 1,
                                "sh:maxCount" => 1)

      values = property_shape(doc, "ex:eShape", "ex:values")
      expect(values).to include("sh:datatype" => "xsd:integer",
                                "sh:minCount" => 1,
                                "sh:maxCount" => 3)
    end

    it "maps SELECT to sh:or branches" do
      loop_edges = property_shape(document, "ex:edge_loopShape",
                                  "ex:loop_edges")
      branches = loop_edges["sh:or"].items.map do |item|
        document.objects(item.id, "sh:class")
      end
      expect(branches).to eq([["ex:edge"], ["ex:edge_logical_structure"]])
    end

    it "maps SELECT over defined types and enumerations to typed branches" do
      select_schema = parse_schema(<<~EXP)
        SCHEMA s;
          TYPE measure = REAL;
          END_TYPE;
          TYPE colour = ENUMERATION OF (red, green);
          END_TYPE;
          TYPE value_select = SELECT (measure, colour);
          END_TYPE;
          ENTITY e;
            chosen : value_select;
          END_ENTITY;
        END_SCHEMA;
      EXP
      doc = Expressir::Turtle.parse(described_class.new(select_schema).export)
      chosen = property_shape(doc, "ex:eShape", "ex:chosen")
      branches = chosen["sh:or"].items.map do |item|
        doc.triples_for(item.id).to_h do |_, predicate, object|
          [predicate, object]
        end
      end
      expect(branches).to eq([
                               { "sh:datatype" => "xsd:double" },
                               {
                                 "sh:datatype" => "xsd:string",
                                 "sh:in" => Expressir::Turtle::Collection.new(
                                   [
                                     Expressir::Turtle::Literal.new("red"),
                                     Expressir::Turtle::Literal.new("green"),
                                   ],
                                 ),
                               },
                             ])
    end

    it "maps nested aggregates to rdf:List element constraints" do
      nested_schema = parse_schema(<<~EXP)
        SCHEMA s;
          ENTITY e;
            grid : ARRAY [1:2] OF LIST [1:?] OF STRING;
          END_ENTITY;
        END_SCHEMA;
      EXP
      doc = Expressir::Turtle.parse(described_class.new(nested_schema).export)
      grid = property_shape(doc, "ex:eShape", "ex:grid")
      expect(grid).to include("sh:class" => "rdf:List",
                              "sh:minCount" => 1,
                              "sh:maxCount" => 2)
    end

    it "maps INVERSE attributes with sh:inversePath and a marker" do
      inverse_schema = parse_schema(<<~EXP)
        SCHEMA s;
          ENTITY a;
            b_ref : b;
          END_ENTITY;
          ENTITY b;
          INVERSE
            a_bs : SET [0:?] OF a FOR b_ref;
          END_ENTITY;
        END_SCHEMA;
      EXP
      doc = Expressir::Turtle.parse(described_class.new(inverse_schema).export)
      inverse = property_shapes(doc, "ex:bShape").first
      path = inverse["sh:path"]
      expect(path).to be_a(Expressir::Turtle::BlankNode)
      expect(doc.objects(path.id, "sh:inversePath")).to eq(["ex:b_ref"])
      expect(inverse).to include(
        "sh:class" => "ex:a",
        "sh:minCount" => 0,
        "rdfs:comment" => Expressir::Turtle::Literal.new("EXPRESS INVERSE"),
      )
      expect(inverse["sh:maxCount"]).to be_nil
    end

    it "annotates DERIVED attributes without requiring them" do
      derived_schema = parse_schema(<<~EXP)
        SCHEMA s;
          ENTITY e;
            name : STRING;
          DERIVE
            display : STRING := name;
          END_ENTITY;
        END_SCHEMA;
      EXP
      doc = Expressir::Turtle.parse(described_class.new(derived_schema).export)
      display = property_shape(doc, "ex:eShape", "ex:display")
      expect(display).to include(
        "sh:datatype" => "xsd:string",
        "sh:minCount" => 0,
        "sh:maxCount" => 1,
        "rdfs:comment" => Expressir::Turtle::Literal.new("EXPRESS DERIVED"),
      )
    end

    it "annotates ABSTRACT entities like the OWL exporter" do
      abstract_schema = parse_schema(<<~EXP)
        SCHEMA s;
          ENTITY base ABSTRACT SUPERTYPE;
            x : STRING;
          END_ENTITY;
          ENTITY sub SUBTYPE OF (base);
          END_ENTITY;
        END_SCHEMA;
      EXP
      doc = Expressir::Turtle.parse(described_class.new(abstract_schema).export)
      expect(doc.objects("ex:baseShape", "rdfs:comment"))
        .to eq([Expressir::Turtle::Literal.new("EXPRESS ABSTRACT SUPERTYPE")])
      expect(doc.objects("ex:subShape", "sh:node")).to eq(["ex:baseShape"])
    end

    it "is deterministic across repeated exports" do
      first = described_class.new(schema).export
      second = described_class.new(schema).export
      expect(first).to eq(second)
      expect(first).to eq(turtle)
    end

    it "honours a caller-supplied base IRI" do
      output = described_class.new(schema, base_iri: "https://example.org/x#")
        .export
      expect(output).to include("@prefix ex: <https://example.org/x#> .")
      expect(output).to include("sh:targetClass ex:cartesian_point")
    end
  end

  describe "consistency with the OWL and JSON Schema exports" do
    let(:owl) { Expressir::Turtle.parse(Expressir::Interop::Owl.new(schema).export) }
    let(:json_schema) { Expressir::Interop::JsonSchema.new(schema).export }

    it "targets the same classes and property IRIs" do
      owl_classes = owl.subjects("a", "owl:Class")
      owl_properties = owl.subjects("a", "owl:ObjectProperty") +
        owl.subjects("a", "owl:DatatypeProperty")
      schema.entities.each do |entity|
        shape = "ex:#{entity.id}Shape"
        explicit = Array(entity.attributes)
          .select { |attr| attr.instance_of?(Expressir::Model::Declarations::Attribute) }
        expect(document.objects(shape, "sh:targetClass"))
          .to eq(["ex:#{entity.id}"])
        expect(owl_classes).to include("ex:#{entity.id}")
        expect(json_schema["$defs"]).to have_key(entity.id)
        expect(property_shapes(document, shape).map { |prop| prop["sh:path"] })
          .to eq(explicit.map { |attr| "ex:#{attr.id}" })
        explicit.each do |attribute|
          expect(owl_properties).to include("ex:#{attribute.id}")
          expect(json_schema["$defs"][entity.id].to_s)
            .to include("\"#{attribute.id}\"")
        end
      end
    end
  end

  describe "JSON-LD shapes serialization" do
    let(:jsonld) do
      JSON.parse(described_class.new(schema).export_jsonld)
    end

    it "carries the shared prefixes and one graph node per entity" do
      context = jsonld["@context"]
      expect(context["ex"]).to eq("https://expressir.org/owl/example_geometry#")
      expect(context["sh"]).to eq("http://www.w3.org/ns/shacl#")
      graph = jsonld["@graph"]
      expect(graph.map { |node| node["@id"] })
        .to eq(schema.entities.map { |entity| "ex:#{entity.id}Shape" })
      graph.each do |node|
        expect(node["@type"]).to eq("sh:NodeShape")
        entity_id = node["@id"].delete_suffix("Shape")
        expect(node["sh:targetClass"]).to eq("@id" => entity_id)
      end
    end

    it "serializes the same property constraints as the Turtle shapes" do
      by_id = jsonld["@graph"].to_h { |node| [node["@id"], node] }
      point = by_id["ex:cartesian_pointShape"]
      expect(point["sh:node"]).to eq([{ "@id" => "ex:pointShape" }])

      x_coordinate = point["sh:property"].find do |prop|
        prop["sh:path"] == { "@id" => "ex:x_coordinate" }
      end
      expect(x_coordinate).to include(
        "sh:datatype" => { "@id" => "xsd:double" },
        "sh:minCount" => 1,
        "sh:maxCount" => 1,
      )

      loop_edges = by_id["ex:edge_loopShape"]["sh:property"].find do |prop|
        prop["sh:path"] == { "@id" => "ex:loop_edges" }
      end
      expect(loop_edges["sh:or"]).to eq(
        "@list" => [
          { "sh:class" => { "@id" => "ex:edge" } },
          { "sh:class" => { "@id" => "ex:edge_logical_structure" } },
        ],
      )
    end

    it "is deterministic and honours base_iri" do
      first = described_class.new(schema).export_jsonld
      second = described_class.new(schema).export_jsonld
      expect(first).to eq(second)

      custom = JSON.parse(
        described_class.new(schema, base_iri: "https://example.org/x#")
          .export_jsonld,
      )
      expect(custom.dig("@context", "ex")).to eq("https://example.org/x#")
    end
  end

  describe "JSON-LD context" do
    let(:context_document) do
      JSON.parse(Expressir::Interop::JsonLd.export(schema))
    end
    let(:context) { context_document["@context"] }

    it "maps entities and attributes to the OWL base IRI namespace" do
      expect(context["@vocab"]).to eq("https://expressir.org/owl/example_geometry#")
      expect(context["ex"]).to eq("https://expressir.org/owl/example_geometry#")
      schema.entities.each do |entity|
        expect(context[entity.id]).to eq("ex:#{entity.id}")
      end
      explicit = schema.entities.flat_map do |entity|
        Array(entity.attributes).filter_map(&:id)
      end
      explicit.each do |name|
        expect(context[name]).to eq("ex:#{name}")
      end
    end

    it "keeps the standard prefixes and deterministic sorted terms" do
      expect(context["sh"]).to eq("http://www.w3.org/ns/shacl#")
      expect(context["rdfs"]).to eq("http://www.w3.org/2000/01/rdf-schema#")
      terms = context.keys.drop(7)
      expect(terms).to eq(terms.sort)
    end

    it "is deterministic and honours a caller-supplied base IRI" do
      first = Expressir::Interop::JsonLd.export(schema)
      second = Expressir::Interop::JsonLd.export(schema)
      expect(first).to eq(second)

      custom = JSON.parse(
        Expressir::Interop::JsonLd.export(
          schema, base_iri: "https://example.org/x#"
        ),
      )
      expect(custom.dig("@context", "@vocab")).to eq("https://example.org/x#")
      expect(custom.dig("@context", "ex")).to eq("https://example.org/x#")
    end

    it "exposes the context through the Shacl helper" do
      expect(described_class.export_context(schema))
        .to eq(Expressir::Interop::JsonLd.export(schema))
    end
  end
end
