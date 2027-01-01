# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "json"
require "tmpdir"

MCP_DEMO_SCHEMA = <<~EXPRESS
  SCHEMA demo;
    CONSTANT
      answer : INTEGER := 42;
    END_CONSTANT;
    TYPE colour = ENUMERATION OF (red, green);
    END_TYPE;
    TYPE label = STRING;
    END_TYPE;
    ENTITY base;
      id : STRING;
      UNIQUE u1 : id;
      WHERE nonempty : LENGTH(id) > 0;
    END_ENTITY;
    ENTITY product SUBTYPE OF (base);
      note : OPTIONAL STRING;
    END_ENTITY;
    FUNCTION double(n : INTEGER) : INTEGER;
      RETURN (n * 2);
    END_FUNCTION;
    RULE base_rule FOR (base);
      WHERE
        ok : SIZEOF(QUERY(b <* base | LENGTH(b.id) = 0)) = 0;
    END_RULE;
  END_SCHEMA;
EXPRESS

MCP_BAD_SCHEMA = <<~EXPRESS
  SCHEMA bad;
    ENTITY e;
      items : LIST [5:2] OF STRING;
    END_ENTITY;
  END_SCHEMA;
EXPRESS

MCP_VALID_POPULATION = <<~P21
  ISO-10303-21;
  HEADER;
  FILE_NAME('demo.p21','2026-12-31T00:00:00',('a'),('o'),'p','s','z');
  FILE_SCHEMA(('DEMO'));
  ENDSEC;
  DATA;
  #1=BASE('b1');
  #2=PRODUCT('p1','note');
  ENDSEC;
  END-ISO-10303-21;
P21

MCP_UNKNOWN_ENTITY_POPULATION = <<~P21
  ISO-10303-21;
  HEADER;
  FILE_NAME('demo.p21','2026-12-31T00:00:00',('a'),('o'),'p','s','z');
  FILE_SCHEMA(('DEMO'));
  ENDSEC;
  DATA;
  #1=BASE('b1');
  #9=NOPE(1);
  ENDSEC;
  END-ISO-10303-21;
P21

MCP_SEMANTIC_FAILURE_POPULATION = <<~P21
  ISO-10303-21;
  HEADER;
  FILE_NAME('demo.p21','2026-12-31T00:00:00',('a'),('o'),'p','s','z');
  FILE_SCHEMA(('DEMO'));
  ENDSEC;
  DATA;
  #1=BASE('b1');
  #2=PRODUCT('', 'note');
  ENDSEC;
  END-ISO-10303-21;
P21

MCP_RULES_FAILURE_POPULATION = <<~P21
  ISO-10303-21;
  HEADER;
  FILE_NAME('demo.p21','2026-12-31T00:00:00',('a'),('o'),'p','s','z');
  FILE_SCHEMA(('DEMO'));
  ENDSEC;
  DATA;
  #1=BASE('');
  #2=PRODUCT('p1', 'note');
  ENDSEC;
  END-ISO-10303-21;
P21

MCP_REMARK_SCHEMA = <<~EXPRESS
  SCHEMA remarks_demo;
    (* block note *)
    TYPE colour = ENUMERATION OF (red, green);
    END_TYPE;
    ENTITY e;
      x : INTEGER; -- tail note
    END_ENTITY;
  END_SCHEMA;
EXPRESS

MCP_COMPARE_BASE = <<~EXPRESS
  SCHEMA cmp_demo;
    ENTITY e;
      x : INTEGER;
    END_ENTITY;
  END_SCHEMA;
EXPRESS

MCP_COMPARE_REVISED = <<~EXPRESS
  SCHEMA cmp_demo;
    ENTITY e;
      x : INTEGER;
      y : STRING;
    END_ENTITY;
    ENTITY f;
      z : INTEGER;
    END_ENTITY;
  END_SCHEMA;
EXPRESS

MCP_PATCH_BASE = <<~EXPRESS
  SCHEMA patch_demo;
    ENTITY keep;
      a : STRING;
    END_ENTITY;
    ENTITY drop;
      b : INTEGER;
    END_ENTITY;
  END_SCHEMA;
EXPRESS

MCP_PATCH_TEXT = <<~PATCH
  PATCH_SCHEMA p TARGET patch_demo;
    DELETE ENTITY drop;
    ENTITY added;
      n : INTEGER;
    END_ENTITY;
  END_PATCH_SCHEMA;
PATCH

MCP_SESSION_SCHEMA = <<~EXPRESS
  SCHEMA session_demo;
    ENTITY e;
      x : INTEGER;
    END_ENTITY;
  END_SCHEMA;
EXPRESS

MCP_LSP_SCHEMA = <<~EXPRESS
  SCHEMA lsp_demo;
    ENTITY base;
      id : STRING;
    END_ENTITY;
    ENTITY product SUBTYPE OF (base);
      base_ref : base;
    END_ENTITY;
  END_SCHEMA;
EXPRESS

MCP_INTERFACE_ROOT = <<~EXPRESS
  SCHEMA support;
    TYPE label = STRING;
    END_TYPE;
  END_SCHEMA;
  SCHEMA root;
    USE FROM support (label AS identifier);
    ENTITY e;
      x : identifier;
    END_ENTITY;
  END_SCHEMA;
EXPRESS

MCP_COVERAGE_SCHEMA = <<~EXPRESS
  SCHEMA cov_demo;
    (* documented entity *)
    ENTITY point;
      x : REAL;
    END_ENTITY;
    ENTITY bare;
      y : REAL;
    END_ENTITY;
  END_SCHEMA;
EXPRESS

MCP_SUPPORT_SCHEMA = <<~EXPRESS
  SCHEMA support;
    TYPE label = STRING;
    END_TYPE;
  END_SCHEMA;
EXPRESS

MCP_ROOT_SCHEMA = <<~EXPRESS
  SCHEMA root;
    USE FROM support (label AS identifier);
    ENTITY e;
      x : identifier;
    END_ENTITY;
  END_SCHEMA;
EXPRESS

RSpec.describe Expressir::Mcp::ToolRegistry do
  let(:registry) { described_class.new }

  def tool_json(name, args = {})
    result = registry.call(name, args)
    expect(result["isError"]).to be_falsey
    JSON.parse(result["content"][0]["text"])
  end

  def tool_error(name, args = {})
    result = registry.call(name, args)
    expect(result["isError"]).to be(true)
    result["content"][0]["text"]
  end

  def with_closure_fixture
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "support.exp"), MCP_SUPPORT_SCHEMA)
      root = File.join(dir, "root.exp")
      File.write(root, MCP_ROOT_SCHEMA)
      yield root
    end
  end

  def p28_document(schema_path, population_path)
    source = File.read(schema_path)
    schema = Expressir::Express::Parser.from_exp(source).schemas.first
    population = Expressir::P21::Parser.parse(File.read(population_path))
    uos = Expressir::P28::Uos.emit(population, schema, schema_ref: "exp01")
    Expressir::P28::Document.emit(
      express: [
        Expressir::P28::Document::ExpressElement.new(
          id: "exp01", schema_name: schema.id, source: source,
        ),
      ],
      units: [uos],
    )
  end

  describe "parse_schema" do
    it "returns a compact inventory by default" do
      result = tool_json("parse_schema", { "source" => MCP_DEMO_SCHEMA })
      schema = result.dig("schemas", 0)
      aggregate_failures do
        expect(result["format"]).to eq("inventory")
        expect(schema["id"]).to eq("demo")
        expect(schema["counts"]).to include(
          "entities" => 2, "types" => 2, "functions" => 1, "rules" => 1,
        )
        expect(schema["declarations"]["entities"]).to contain_exactly("base", "product")
        expect(result["totals"]["entities"]).to eq(2)
      end
    end

    it "returns the model wire when format=wire" do
      result = tool_json("parse_schema", { "source" => MCP_DEMO_SCHEMA, "format" => "wire" })
      aggregate_failures do
        expect(result["format"]).to eq("wire")
        expect(result["schemas"]).to eq(["demo"])
        expect(result.dig("wire", "schemas", 0, "id")).to eq("demo")
      end
    end

    it "reports parse failures, unknown formats and missing inputs as errors" do
      aggregate_failures do
        expect(tool_error("parse_schema", { "source" => "SCHEMA broken;\nENTITY e\n ???\n" }))
          .to include("Failed to parse schema")
        expect(tool_error("parse_schema", { "source" => MCP_DEMO_SCHEMA, "format" => "yaml" }))
          .to include("unknown format")
        expect(tool_error("parse_schema", {})).to include("provide source")
      end
    end
  end

  describe "check" do
    it "returns a clean report for a well-formed schema" do
      result = tool_json("check", { "source" => MCP_DEMO_SCHEMA })
      aggregate_failures do
        expect(result["valid"]).to be(true)
        expect(result["errors"]).to eq([])
        expect(result["notes"]).to be_an(Array)
      end
    end

    it "reports clause-cited errors" do
      result = tool_json("check", { "source" => MCP_BAD_SCHEMA })
      aggregate_failures do
        expect(result["valid"]).to be(false)
        expect(result["errors"]).not_to be_empty
        expect(result["errors"].first.keys).to include("id", "severity", "schema", "message")
      end
    end

    it "adds dialect diagnostics when asked" do
      result = tool_json("check", { "source" => MCP_DEMO_SCHEMA, "dialect" => "2004" })
      expect(result).to include("valid", "errors", "warnings", "notes")
    end

    it "rejects invalid dialects and unparseable source" do
      aggregate_failures do
        expect(tool_error("check", { "source" => MCP_DEMO_SCHEMA, "dialect" => "2010" }))
          .to include("dialect must be")
        expect(tool_error("check", { "source" => "$$$ not express" })).not_to be_empty
      end
    end

    it "returns a deterministic SARIF 2.1.0 report when format is sarif" do
      args = {
        "source" => MCP_BAD_SCHEMA, "format" => "sarif",
        "artifact_path" => "schemas/bad.exp"
      }
      first = tool_json("check", args)
      second = tool_json("check", args)
      aggregate_failures do
        expect(first).to eq(second)
        expect(first["version"]).to eq("2.1.0")
        expect(first.dig("runs", 0, "tool", "driver", "name"))
          .to eq("Expressir")
        expect(first.dig("runs", 0, "results")).not_to be_empty
        expect(first.dig("runs", 0, "results", 0, "locations", 0,
                         "physicalLocation", "artifactLocation", "uri"))
          .to eq("schemas/bad.exp")
      end
    end

    it "validates the check format and artifact_path options" do
      aggregate_failures do
        expect(tool_error("check", { "source" => MCP_DEMO_SCHEMA, "format" => "xml" }))
          .to include("format must be one of")
        expect(tool_error("check", { "source" => MCP_DEMO_SCHEMA,
                                     "artifact_path" => "a.exp" }))
          .to include("requires format sarif")
        expect(tool_error("check", { "path" => "x.exp", "format" => "sarif",
                                     "artifact_path" => "a.exp" }))
          .to include("requires source")
        expect(tool_error("check", { "source" => MCP_DEMO_SCHEMA,
                                     "format" => "sarif",
                                     "artifact_path" => "" }))
          .to include("artifact_path must be")
      end
    end
  end

  describe "format" do
    it "formats source and honours the remark options" do
      default = tool_json("format", { "source" => MCP_REMARK_SCHEMA })
      stripped = tool_json("format", { "source" => MCP_REMARK_SCHEMA, "no_remarks" => true })
      kept = tool_json(
        "format",
        { "source" => MCP_REMARK_SCHEMA, "no_remarks" => true,
          "keep_untagged_remarks" => true },
      )
      aggregate_failures do
        expect(default["text"]).to include("SCHEMA remarks_demo;")
        expect(default["text"]).to include("block note")
        expect(default["text"]).to include("tail note")
        expect(stripped["text"]).not_to include("block note")
        expect(stripped["text"]).not_to include("tail note")
        expect(kept["text"]).to include("block note")
        expect(kept["text"]).to include("tail note")
      end
    end

    it "formats a model wire from parse_schema" do
      wire = tool_json("parse_schema", { "source" => MCP_DEMO_SCHEMA, "format" => "wire" })["wire"]
      result = tool_json("format", { "wire" => wire })
      aggregate_failures do
        expect(result["text"]).to include("SCHEMA demo;")
        expect(result["text"]).to include("ENTITY product")
        expect(result["text"]).to include("FUNCTION double")
      end
    end

    it "rejects malformed wires and invalid options" do
      aggregate_failures do
        expect(tool_error("format", { "wire" => "{not json" })).to include("not valid JSON")
        expect(tool_error("format", { "source" => MCP_DEMO_SCHEMA, "no_remarks" => "yes" }))
          .to include("must be a boolean")
        expect(tool_error("format", {})).to include("provide source")
      end
    end
  end

  describe "validate_population" do
    it "validates a conforming population" do
      result = tool_json(
        "validate_population",
        { "schema_source" => MCP_DEMO_SCHEMA, "population_source" => MCP_VALID_POPULATION },
      )
      aggregate_failures do
        expect(result["valid"]).to be(true)
        expect(result["errors"]).to eq([])
      end
    end

    it "reports unknown entity errors" do
      result = tool_json(
        "validate_population",
        { "schema_source" => MCP_DEMO_SCHEMA,
          "population_source" => MCP_UNKNOWN_ENTITY_POPULATION },
      )
      aggregate_failures do
        expect(result["valid"]).to be(false)
        expect(result["errors"].map { |note| note["id"] }).to include("p21_unknown_entity")
      end
    end

    it "accepts the Part 21 JSON interchange shape" do
      population = Expressir::P21::Json.to_value(
        Expressir::P21::Parser.parse(MCP_VALID_POPULATION),
      )
      result = tool_json(
        "validate_population",
        { "schema_source" => MCP_DEMO_SCHEMA, "population" => population },
      )
      expect(result["valid"]).to be(true)
    end

    it "reports malformed populations and missing inputs as errors" do
      aggregate_failures do
        expect(tool_error("validate_population",
                          { "schema_source" => MCP_DEMO_SCHEMA,
                            "population_source" => "not p21" })).not_to be_empty
        expect(tool_error("validate_population", { "schema_source" => MCP_DEMO_SCHEMA }))
          .to include("provide population")
        expect(tool_error("validate_population", { "population_source" => MCP_VALID_POPULATION }))
          .to include("provide schema")
      end
    end
  end

  describe "validate_population_semantic" do
    it "passes a conforming population" do
      result = tool_json(
        "validate_population_semantic",
        { "schema_source" => MCP_DEMO_SCHEMA,
          "population_source" => MCP_VALID_POPULATION },
      )
      aggregate_failures do
        expect(result["valid"]).to be(true)
        expect(result["findings"]).to eq([])
      end
    end

    it "reports WHERE-rule findings" do
      result = tool_json(
        "validate_population_semantic",
        { "schema_source" => MCP_DEMO_SCHEMA,
          "population_source" => MCP_SEMANTIC_FAILURE_POPULATION },
      )
      aggregate_failures do
        expect(result["valid"]).to be(false)
        expect(result["findings"].map { |finding| finding["rule_id"] }).to include("nonempty")
      end
    end

    it "errors when the population or schema is missing" do
      aggregate_failures do
        expect(tool_error("validate_population_semantic",
                          { "schema_source" => MCP_DEMO_SCHEMA }))
          .to include("provide population")
        expect(tool_error("validate_population_semantic",
                          { "population_source" => MCP_VALID_POPULATION }))
          .to include("provide schema")
      end
    end
  end

  describe "type_population" do
    it "types instances with their supertypes" do
      result = tool_json(
        "type_population",
        { "schema_source" => MCP_DEMO_SCHEMA, "population_source" => MCP_VALID_POPULATION },
      )
      product = result["instances"].find { |entry| entry["id"] == "#2" }
      aggregate_failures do
        expect(result["valid"]).to be(true)
        expect(product["keywords"]).to eq(["PRODUCT"])
        expect(product["entities"]).to eq(["product", "base"])
      end
    end

    it "reports typing issues for unknown keywords" do
      result = tool_json(
        "type_population",
        { "schema_source" => MCP_DEMO_SCHEMA,
          "population_source" => MCP_UNKNOWN_ENTITY_POPULATION },
      )
      aggregate_failures do
        expect(result["valid"]).to be(false)
        expect(result["instances"].flat_map { |entry| entry["issues"] }).not_to be_empty
      end
    end

    it "errors when the schema is missing" do
      expect(tool_error("type_population", { "population_source" => MCP_VALID_POPULATION }))
        .to include("provide schema")
    end
  end

  describe "xref" do
    it "renders the cross-reference report" do
      result = tool_json(
        "xref",
        { "schema_source" => MCP_DEMO_SCHEMA, "population_source" => MCP_VALID_POPULATION },
      )
      aggregate_failures do
        expect(result["format"]).to eq("eengine-xref")
        expect(result["engine"]).to be_a(String)
        expect(result["report"]).to include("/* Schemata: DEMO */")
        expect(result["report"]).to include("#1=BASE")
        expect(result["report"]).to include("BASE.id: 'b1'")
        expect(result["report"]).to include("  refs: <<None>>")
      end
    end

    it "reports invalid populations and missing inputs as errors" do
      aggregate_failures do
        expect(tool_error("xref",
                          { "schema_source" => MCP_DEMO_SCHEMA,
                            "population_source" => "not p21" })).not_to be_empty
        expect(tool_error("xref", { "schema_source" => MCP_DEMO_SCHEMA }))
          .to include("provide population")
      end
    end
  end

  describe "compare" do
    it "compares schemas and derives a patch" do
      result = tool_json(
        "compare",
        { "base_source" => MCP_COMPARE_BASE, "revised_source" => MCP_COMPARE_REVISED,
          "patch" => true },
      )
      deltas = result["deltas"].map { |delta| [delta["op"], delta["path"]] }
      aggregate_failures do
        expect(result["base"]).to eq("cmp_demo")
        expect(result["revised"]).to eq("cmp_demo")
        expect(result["counts"]).to eq("added" => 2, "removed" => 0, "changed" => 1)
        expect(deltas).to include(
          ["added", "cmp_demo.f"], ["added", "cmp_demo.e.y"], ["changed", "cmp_demo.e"]
        )
        expect(result["patch"]).to include("PATCH_SCHEMA cmp_demo_patch TARGET cmp_demo;")
      end
    end

    it "errors on missing or unparseable inputs" do
      aggregate_failures do
        expect(tool_error("compare", { "base_source" => MCP_COMPARE_BASE }))
          .to include("provide revised_source")
        expect(tool_error("compare",
                          { "base_source" => "$$$", "revised_source" => MCP_COMPARE_REVISED }))
          .not_to be_empty
      end
    end
  end

  describe "patch" do
    it "applies a patch schema and returns formatted EXPRESS" do
      result = tool_json(
        "patch", { "base_source" => MCP_PATCH_BASE, "patch" => MCP_PATCH_TEXT }
      )
      aggregate_failures do
        expect(result["schema"]).to eq("patch_demo")
        expect(result["text"]).to include("ENTITY keep")
        expect(result["text"]).to include("ENTITY added")
        expect(result["text"]).not_to include("ENTITY drop")
      end
    end

    it "errors on invalid patches and missing inputs" do
      aggregate_failures do
        bad_patch = "PATCH_SCHEMA p TARGET patch_demo;\n  DELETE ENTITY missing;\nEND_PATCH_SCHEMA;\n"
        expect(tool_error("patch", { "base_source" => MCP_PATCH_BASE, "patch" => bad_patch }))
          .to include("patch failed")
        expect(tool_error("patch", { "base_source" => MCP_PATCH_BASE }))
          .to include("provide patch")
      end
    end
  end

  describe "interop" do
    it "renders every target notation" do
      json_schema = tool_json("interop", { "source" => MCP_DEMO_SCHEMA, "format" => "json_schema" })
      owl = tool_json(
        "interop",
        { "source" => MCP_DEMO_SCHEMA, "format" => "owl",
          "base_iri" => "https://example.test/demo#" },
      )
      xsd = tool_json("interop", { "source" => MCP_DEMO_SCHEMA, "format" => "xsd" })
      dim = tool_json("interop", { "source" => MCP_DEMO_SCHEMA, "format" => "expressg_dim" })
      xmi = tool_json("interop", { "source" => MCP_DEMO_SCHEMA, "format" => "xmi" })
      shacl = tool_json("interop", { "source" => MCP_DEMO_SCHEMA, "format" => "shacl" })
      jsonld = tool_json("interop", { "source" => MCP_DEMO_SCHEMA, "format" => "jsonld" })
      aggregate_failures do
        expect(json_schema.dig("document", "$defs")).to include("base", "product")
        expect(owl["document"]).to include("owl:Class")
        expect(owl["document"]).to include("https://example.test/demo#")
        expect(xsd["document"]).to include("xs:schema")
        expect(dim.dig("document", "dim")).to eq("0.2")
        expect(dim.dig("document", "notation")).to eq("express-g")
        expect(dim.dig("document", "graph", "children").map { |n| n["id"] })
          .to include("entity-base", "entity-product")
        expect(xmi["document"]).to include("xmi:XMI")
        expect(shacl["document"]).to include("sh:NodeShape")
        expect(jsonld.dig("document", "@context")).to include("ex")
      end
    end

    it "renders the EXPRESS-G SVG through etassia when DIM 0.2 is supported" do
      result = registry.call(
        "interop",
        { "source" => MCP_DEMO_SCHEMA, "format" => "expressg" },
      )
      if result["isError"]
        message = result["content"][0]["text"]
        expect(message).to include("etassia")
        skip "etassia DIM 0.2 renderer not available: #{message}"
      end
      svg = JSON.parse(result["content"][0]["text"])
      expect(svg["document"]).to include("<svg")
    end

    it "rejects unknown formats and missing inputs" do
      aggregate_failures do
        expect(tool_error("interop", { "source" => MCP_DEMO_SCHEMA, "format" => "dot" }))
          .to include("format must be one of")
        expect(tool_error("interop", { "format" => "owl" })).to include("provide source")
      end
    end
  end

  describe "evaluate" do
    it "evaluates expressions with and without a schema" do
      bound = tool_json(
        "evaluate",
        { "kind" => "expression", "expression" => "x * 2 + 1",
          "variables" => { "x" => 20 } },
      )
      plain = tool_json("evaluate", { "kind" => "expression", "expression" => "1 + 2" })
      aggregate_failures do
        expect(bound["value"]).to eq(41)
        expect(plain["value"]).to eq(3)
      end
    end

    it "calls builtins and schema functions" do
      builtin = tool_json(
        "evaluate",
        { "kind" => "builtin", "builtin" => "SIZEOF", "arguments" => [[1, 2, 3]] },
      )
      function = tool_json(
        "evaluate",
        { "kind" => "function", "schema_source" => MCP_DEMO_SCHEMA,
          "function" => "double", "arguments" => [21] },
      )
      aggregate_failures do
        expect(builtin["value"]).to eq(3)
        expect(function["value"]).to eq(42)
      end
    end

    it "checks WHERE rules over a population" do
      valid = tool_json(
        "evaluate",
        { "kind" => "rules", "schema_source" => MCP_DEMO_SCHEMA,
          "population_source" => MCP_VALID_POPULATION },
      )
      invalid = tool_json(
        "evaluate",
        { "kind" => "rules", "schema_source" => MCP_DEMO_SCHEMA,
          "population_source" => MCP_RULES_FAILURE_POPULATION },
      )
      aggregate_failures do
        expect(valid["valid"]).to be(true)
        expect(invalid["valid"]).to be(false)
        expect(invalid["results"].map { |result| result["status"] }).to include("fail")
      end
    end

    it "checks population rules" do
      valid = tool_json(
        "evaluate",
        { "kind" => "population", "schema_source" => MCP_DEMO_SCHEMA,
          "population_source" => MCP_VALID_POPULATION },
      )
      invalid = tool_json(
        "evaluate",
        { "kind" => "population", "schema_source" => MCP_DEMO_SCHEMA,
          "population_source" => MCP_SEMANTIC_FAILURE_POPULATION },
      )
      aggregate_failures do
        expect(valid["valid"]).to be(true)
        expect(invalid["valid"]).to be(false)
        expect(invalid["findings"].map { |finding| finding["rule_id"] })
          .to include("nonempty")
      end
    end

    it "reports evaluation failures as tool errors" do
      aggregate_failures do
        expect(tool_error("evaluate", { "kind" => "expression", "expression" => "1 + *" }))
          .not_to be_empty
        expect(tool_error("evaluate",
                          { "kind" => "function", "schema_source" => MCP_DEMO_SCHEMA,
                            "function" => "missing" }))
          .to include("no function")
        expect(tool_error("evaluate", { "kind" => "function", "function" => "double" }))
          .to include("requires a schema")
        expect(tool_error("evaluate",
                          { "kind" => "builtin", "builtin" => "NOPE", "arguments" => [] }))
          .not_to be_empty
        expect(tool_error("evaluate", { "kind" => "expression" }))
          .to include("requires an expression")
        expect(tool_error("evaluate", { "kind" => "bogus" })).to include("kind must be one of")
      end
    end
  end

  describe "p28" do
    let(:p28_dir) { File.expand_path("../../fixtures/p28", __dir__) }
    let(:schema_path) { File.join(p28_dir, "translation_demo.exp") }
    let(:population_path) { File.join(p28_dir, "translation_demo.p21") }

    it "derives the XML Schema" do
      result = tool_json("p28", { "operation" => "xsd", "schema_path" => schema_path })
      aggregate_failures do
        expect(result["operation"]).to eq("xsd")
        expect(result["schema"]).to eq("translation_demo")
        expect(result["xml"]).to include("xs:schema")
        expect(result["xml"]).to include("Translation")
      end
    end

    it "emits uos XML and parses it back to Part 21" do
      emitted = tool_json(
        "p28",
        { "operation" => "uos_emit", "schema_path" => schema_path,
          "population_path" => population_path },
      )
      parsed = tool_json(
        "p28",
        { "operation" => "uos_parse", "schema_path" => schema_path,
          "xml" => emitted["xml"] },
      )
      aggregate_failures do
        expect(emitted["xml"]).to include(":uos")
        expect(parsed["p21"]).to include("ISO-10303-21;")
        expect(parsed["p21"]).to include("Luftsack")
        expect(parsed["population"]["instances"].keys).to include("#1")
      end
    end

    it "parses an iso_10303_28 document" do
      xml = p28_document(schema_path, population_path)
      result = tool_json("p28", { "operation" => "document_parse", "xml" => xml })
      aggregate_failures do
        expect(result["express"].map { |entry| entry["id"] }).to include("exp01")
        expect(result["schemas"]).to include("exp01")
        expect(result["units"].keys).to include("exp01")
      end
    end

    it "reports invalid operations, XML and missing inputs as errors" do
      aggregate_failures do
        expect(tool_error("p28", { "operation" => "bogus" }))
          .to include("operation must be one of")
        expect(tool_error("p28", { "operation" => "document_parse", "xml" => "<other/>" }))
          .not_to be_empty
        expect(tool_error("p28", { "operation" => "document_parse" }))
          .to include("provide xml")
        expect(tool_error("p28", { "operation" => "xsd" })).to include("provide schema_source")
      end
    end
  end

  describe "remarks" do
    it "scans remarks with positions and formats" do
      source = <<~EXPRESS
        -- head note
        SCHEMA scan_demo;
          (* block note *)
          ENTITY e;
            x : INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      result = tool_json("remarks", { "source" => source })
      texts = result["remarks"].map { |remark| remark["text"] }
      aggregate_failures do
        expect(result["count"]).to be >= 2
        expect(texts).to include(a_string_including("head note"))
        expect(texts).to include(a_string_including("block note"))
        expect(result["remarks"].first.keys)
          .to include("position", "end_position", "line", "text", "tag", "format")
      end
    end

    it "reports missing inputs and bad options as errors" do
      aggregate_failures do
        expect(tool_error("remarks", {})).to include("provide source")
        expect(tool_error("remarks", { "source" => "SCHEMA e; END_SCHEMA;", "annotations" => "yes" }))
          .to include("must be a boolean")
      end
    end
  end

  describe "session" do
    let(:source) { MCP_SESSION_SCHEMA }
    let(:edited) { source.sub("x : INTEGER;", "x : INTEGER;\n    y : STRING;") }

    it "creates a session, exposes the wire and applies edits" do
      created = tool_json("session", { "operation" => "new", "source" => source })
      id = created["session_id"]
      wire = tool_json("session", { "operation" => "wire", "session_id" => id })
      applied = tool_json("session", { "operation" => "apply_edit", "session_id" => id,
                                       "source" => edited })
      updated = tool_json("session", { "operation" => "wire", "session_id" => id })
      attributes = updated.dig("wire", "schemas", 0, "entities", 0, "attributes")
        .map { |attribute| attribute["id"] }
      aggregate_failures do
        expect(created["schemas"]).to eq(["session_demo"])
        expect(wire.dig("wire", "schemas", 0, "id")).to eq("session_demo")
        expect(applied["has_tree"]).to be(true)
        expect(attributes).to include("x", "y")
      end
    end

    it "applies explicit byte span edits" do
      created = tool_json("session", { "operation" => "new", "source" => source })
      id = created["session_id"]
      offset = source.index("INTEGER")
      applied = tool_json(
        "session",
        { "operation" => "apply_edit", "session_id" => id, "offset" => offset,
          "old_length" => "INTEGER".bytesize, "text" => "REAL" },
      )
      wire = tool_json("session", { "operation" => "wire", "session_id" => id })
      rendered = JSON.generate(wire["wire"])
      aggregate_failures do
        expect(applied["has_tree"]).to be(true)
        expect(rendered).to include("DataTypes::Real")
        expect(rendered).not_to include("DataTypes::Integer")
      end
    end

    it "survives a failed edit through a full reparse" do
      created = tool_json("session", { "operation" => "new", "source" => source })
      id = created["session_id"]
      broken = source.sub("x : INTEGER;", "x : ;")
      error = tool_error("session", { "operation" => "apply_edit", "session_id" => id,
                                      "source" => broken })
      dead_wire = tool_error("session", { "operation" => "wire", "session_id" => id })
      recovered = tool_json("session", { "operation" => "apply_edit", "session_id" => id,
                                         "source" => edited })
      wire = tool_json("session", { "operation" => "wire", "session_id" => id })
      aggregate_failures do
        expect(error).not_to be_empty
        expect(dead_wire).to include("no parse tree")
        expect(recovered["has_tree"]).to be(true)
        expect(wire.dig("wire", "schemas", 0, "id")).to eq("session_demo")
      end
    end

    it "applies stateless edits" do
      offset = source.index("INTEGER")
      result = tool_json(
        "session",
        { "operation" => "edit", "source" => source,
          "edits" => [{ "offset" => offset, "length" => "INTEGER".bytesize,
                        "text" => "REAL" }] },
      )
      aggregate_failures do
        expect(result["source"]).to include("x : REAL;")
        expect(JSON.generate(result["wire"])).to include("DataTypes::Real")
      end
    end

    it "lists and closes sessions and rejects unknown sessions" do
      created = tool_json("session", { "operation" => "new", "session_id" => "alpha",
                                       "source" => source })
      listed = tool_json("session", { "operation" => "list" })
      closed = tool_json("session", { "operation" => "close",
                                      "session_id" => created["session_id"] })
      aggregate_failures do
        expect(listed["sessions"]).to include("alpha")
        expect(closed["closed"]).to be(true)
        expect(tool_error("session", { "operation" => "wire", "session_id" => "alpha" }))
          .to include("unknown session_id")
        expect(tool_error("session", { "operation" => "new", "source" => "not express" }))
          .not_to be_empty
        expect(tool_error("session", { "operation" => "bogus" }))
          .to include("operation must be one of")
      end
    end
  end

  describe "schema_inventory" do
    it "reports counts, declaration names and interfaces" do
      result = tool_json("schema_inventory", { "source" => MCP_INTERFACE_ROOT })
      root = result["schemas"].find { |schema| schema["id"] == "root" }
      support = result["schemas"].find { |schema| schema["id"] == "support" }
      aggregate_failures do
        expect(result["totals"]["entities"]).to eq(1)
        expect(result["totals"]["types"]).to eq(1)
        expect(support["declarations"]["types"]).to eq(["label"])
        expect(root["declarations"]["entities"]).to eq(["e"])
        expect(root["interfaces"].first).to include(
          "kind" => "USE", "schema" => "support",
          "items" => ["label AS identifier"]
        )
      end
    end

    it "errors when no input is supplied" do
      expect(tool_error("schema_inventory", {})).to include("provide source")
    end
  end

  describe "coverage" do
    it "reports coverage for a file path" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "cov.exp")
        File.write(path, MCP_COVERAGE_SCHEMA)
        result = tool_json("coverage", { "path" => path })
        aggregate_failures do
          expect(result["overall"]["total"]).to be >= 3
          expect(result["overall"]).to include("coverage")
          expect(result["files"]).not_to be_empty
        end
      end
    end

    it "reports coverage for source" do
      result = tool_json("coverage", { "source" => MCP_COVERAGE_SCHEMA })
      expect(result["overall"]["total"]).to be >= 3
    end

    it "errors on missing paths and bad skip types" do
      aggregate_failures do
        expect(tool_error("coverage", {})).to include("provide source")
        expect(tool_error("coverage", { "path" => "/no/such/file.exp" }))
          .to include("file not found")
        expect(tool_error("coverage", { "source" => MCP_COVERAGE_SCHEMA, "skip_types" => "TYPE" }))
          .to include("skip_types must be")
      end
    end
  end

  describe "concat_schema" do
    it "concatenates the interface closure" do
      with_closure_fixture do |root|
        result = tool_json("concat_schema", { "path" => root })
        aggregate_failures do
          expect(result["root"]).to eq("root")
          expect(result["schemas"]).to match_array(%w[root support])
          expect(result["artifact"]).to include("Concatenated File produced by")
          expect(result["artifact"]).to include("SCHEMA root;")
          expect(result["artifact"]).to include("SCHEMA support;")
        end
      end
    end

    it "errors on missing roots and unresolved interfaces" do
      aggregate_failures do
        expect(tool_error("concat_schema", {})).to include("requires path")
        expect(tool_error("concat_schema", { "path" => "/no/such/root.exp" }))
          .to include("file not found")
        Dir.mktmpdir do |dir|
          orphan = File.join(dir, "orphan.exp")
          File.write(orphan, "SCHEMA orphan;\n  USE FROM missing (thing);\nEND_SCHEMA;\n")
          expect(tool_error("concat_schema", { "path" => orphan })).to include("not found")
        end
      end
    end
  end

  describe "flatten_schema" do
    it "flattens the interface closure to a longform schema" do
      with_closure_fixture do |root|
        result = tool_json("flatten_schema", { "path" => root })
        aggregate_failures do
          expect(result["root"]).to eq("root")
          expect(result["longform_name"]).to eq("root_lf")
          expect(result["text"]).to include("SCHEMA root_lf;")
          expect(result["text"]).not_to include("USE FROM")
        end
      end
    end

    it "flattens a source input" do
      result = tool_json("flatten_schema", { "source" => MCP_SESSION_SCHEMA })
      aggregate_failures do
        expect(result["longform_name"]).to eq("session_demo_lf")
        expect(result["text"]).to include("ENTITY e;")
      end
    end

    it "rejects unknown extenders and missing inputs" do
      aggregate_failures do
        expect(tool_error("flatten_schema", { "source" => MCP_SESSION_SCHEMA,
                                              "extenders" => "some" }))
          .to include("extenders must be")
        expect(tool_error("flatten_schema", {})).to include("provide source")
      end
    end
  end

  describe "slice_schema" do
    it "slices a root schema through its interface closure" do
      with_closure_fixture do |root|
        result = tool_json("slice_schema", { "path" => root, "roots" => ["e"] })

        aggregate_failures do
          expect(result["root"]).to eq("root")
          expect(result["schemas"]).to eq(%w[root support])
          expect(result["roots"]).to eq([
                                          { "schema" => "root", "kind" => "entity",
                                            "id" => "e" },
                                        ])
          expect(result["text"]).to include("SCHEMA root;")
          expect(result["text"]).to include("label AS identifier")
          expect(result["text"]).to include("SCHEMA support;")
          expect(result).not_to have_key("dim")
          expect(result.dig("manifest", "stats", "unresolved")).to eq(0)
          parsed = Expressir::Express::Parser.from_exp(result["text"])
          expect(Expressir::Express::Checker.new(parsed).check.errors).to be_empty
        end
      end
    end

    it "accepts source with a schema and kind-specific roots, and adds DIM metadata" do
      source = <<~EXPRESS
        SCHEMA lib;
        TYPE label = STRING; END_TYPE;
        END_SCHEMA;
        SCHEMA consumer;
        USE FROM lib (label);
        ENTITY item;
          x : label;
        END_ENTITY;
        ENTITY other;
          y : INTEGER;
        END_ENTITY;
        END_SCHEMA;
      EXPRESS
      result = tool_json("slice_schema",
                         { "source" => source, "schema" => "consumer",
                           "entities" => ["item"], "metadata" => "dim" })

      aggregate_failures do
        expect(result["schemas"]).to eq(%w[consumer lib])
        expect(result["text"]).to include("ENTITY item;")
        expect(result["text"]).not_to include("other")
        expect(result.dig("manifest", "roots", 0))
          .to eq("schema" => "consumer", "kind" => "entity", "id" => "item")
        expect(result.dig("dim", "dim")).to eq("0.2")
        expect(result.dig("dim", "graph", "children").map { |c| c["id"] })
          .to contain_exactly("schema-consumer", "schema-lib")
      end
    end

    it "loads a repository from paths" do
      Dir.mktmpdir do |dir|
        lib = File.join(dir, "lib.exp")
        consumer = File.join(dir, "consumer.exp")
        File.write(lib, <<~EXPRESS)
          SCHEMA lib;
          TYPE label = STRING; END_TYPE;
          END_SCHEMA;
        EXPRESS
        File.write(consumer, <<~EXPRESS)
          SCHEMA consumer;
          USE FROM lib (label);
          ENTITY item;
            x : label;
          END_ENTITY;
          END_SCHEMA;
        EXPRESS
        result = tool_json("slice_schema",
                           { "paths" => [consumer, lib],
                             "roots" => { "entities" => ["item"] } })

        aggregate_failures do
          expect(result["root"]).to eq("consumer")
          expect(result["schemas"]).to eq(%w[consumer lib])
          expect(result["text"]).to include("USE FROM lib")
          expect(result["text"]).to include("ENTITY item;")
          expect(result["text"]).to include("SCHEMA lib;")
        end

        selected = tool_json("slice_schema",
                             { "paths" => [consumer, lib],
                               "schema" => "lib",
                               "roots" => { "types" => ["label"] } })
        aggregate_failures do
          expect(selected["root"]).to eq("lib")
          expect(selected["schemas"]).to eq(["lib"])
          expect(selected["text"]).to include("TYPE label = STRING;")
        end
      end
    end

    it "reports unresolved references and fails as an error in strict mode" do
      source = <<~EXPRESS
        SCHEMA broken;
        ENTITY e;
          x : missing_type;
        END_ENTITY;
        END_SCHEMA;
      EXPRESS
      result = tool_json("slice_schema", { "source" => source, "roots" => ["e"] })
      aggregate_failures do
        expect(result.dig("manifest", "unresolved", 0))
          .to include("reference" => "missing_type", "context" => "type")
        expect(tool_error("slice_schema",
                          { "source" => source, "roots" => ["e"],
                            "strict" => true }))
          .to include("unresolved reference")
      end
    end

    it "rejects missing roots, unresolved roots and bad metadata" do
      aggregate_failures do
        expect(tool_error("slice_schema", {})).to include("provide source")
        expect(tool_error("slice_schema", { "source" => MCP_SESSION_SCHEMA }))
          .to include("provide roots")
        expect(tool_error("slice_schema", { "source" => MCP_SESSION_SCHEMA,
                                            "roots" => ["nope"] }))
          .to include("unresolved root 'nope'")
        expect(tool_error("slice_schema", { "source" => MCP_SESSION_SCHEMA,
                                            "roots" => ["e"],
                                            "metadata" => "xml" }))
          .to include("metadata must be one of")
        expect(tool_error("slice_schema", { "source" => MCP_SESSION_SCHEMA,
                                            "roots" => ["e"],
                                            "entities" => "e" }))
          .to include("entities must be an array")
      end
    end
  end

  describe "lsp_symbols" do
    it "lists document symbols in LSP shape" do
      result = tool_json("lsp_symbols", { "source" => MCP_LSP_SCHEMA })
      names = result["symbols"].map { |symbol| symbol["name"] }
      base = result["symbols"].find { |symbol| symbol["name"] == "base" }
      aggregate_failures do
        expect(names).to include("lsp_demo", "base", "product")
        expect(base["kind"]).to eq(5)
        expect(base["range"]).to include("start", "end")
        expect(base["selectionRange"]).to include("start", "end")
      end
    end

    it "errors on unparseable source and missing inputs" do
      aggregate_failures do
        expect(tool_error("lsp_symbols", { "source" => "$$$" })).not_to be_empty
        expect(tool_error("lsp_symbols", {})).to include("provide source")
      end
    end
  end

  describe "lsp_inventory" do
    it "lists declarations and resolved references" do
      result = tool_json("lsp_inventory", { "source" => MCP_LSP_SCHEMA })
      base = result["declarations"].find do |declaration|
        declaration["id"] == "base" && declaration["class"].include?("Entity")
      end
      references = result["references"].select { |ref| ref["id"] == "base" }
      aggregate_failures do
        expect(base).not_to be_nil
        expect(base["path"]).to eq("document.exp.lsp_demo.base")
        expect(references.size).to eq(2)
        expect(references.map { |ref| ref["base_path"] })
          .to all(eq("document.exp.lsp_demo.base"))
      end
    end

    it "errors on unparseable source" do
      expect(tool_error("lsp_inventory", { "source" => "$$$" })).not_to be_empty
    end
  end

  describe "lsp_rename_edits" do
    it "computes edits from a position" do
      result = tool_json(
        "lsp_rename_edits",
        { "source" => MCP_LSP_SCHEMA, "position" => { "line" => 1, "character" => 9 },
          "new_name" => "foundation" },
      )
      aggregate_failures do
        expect(result["edits"].size).to eq(3)
        expect(result["edits"].map { |edit| edit["newText"] }.uniq).to eq(["foundation"])
        expect(result["changes"].values.first.size).to eq(3)
      end
    end

    it "computes edits from a symbol path" do
      result = tool_json(
        "lsp_rename_edits",
        { "source" => MCP_LSP_SCHEMA, "symbol_path" => "document.exp.lsp_demo.base",
          "new_name" => "foundation" },
      )
      aggregate_failures do
        expect(result["edits"].map { |edit| edit["byte_start"] }.uniq.size).to eq(3)
        expect(result["edits"].first["range"]).to include("start", "end")
        expect(result["uri"]).to eq("file://document.exp")
      end
    end

    it "reports unknown targets and missing new_name as errors" do
      aggregate_failures do
        expect(tool_error("lsp_rename_edits",
                          { "source" => MCP_LSP_SCHEMA,
                            "symbol_path" => "document.exp.lsp_demo.missing",
                            "new_name" => "x" }))
          .to include("no declaration")
        expect(tool_error("lsp_rename_edits",
                          { "source" => MCP_LSP_SCHEMA,
                            "position" => { "line" => 0, "character" => 0 },
                            "new_name" => "x" }))
          .to include("no declaration or reference")
        expect(tool_error("lsp_rename_edits",
                          { "source" => MCP_LSP_SCHEMA,
                            "position" => { "line" => 1, "character" => 9 } }))
          .to include("new_name")
      end
    end

    it "rejects a rename that produces invalid EXPRESS" do
      expect(tool_error("lsp_rename_edits",
                        { "source" => MCP_LSP_SCHEMA,
                          "symbol_path" => "document.exp.lsp_demo.base",
                          "new_name" => "1bad" }))
        .to include("invalid EXPRESS")
    end
  end

  describe "migrate" do
    let(:legacy_source) do
      <<~EXP
        SCHEMA legacy;
          ENTITY sup SUPERTYPE OF (ONEOF(a, b));
          END_ENTITY;
          ENTITY a SUBTYPE OF (sup); END_ENTITY;
          ENTITY b SUBTYPE OF (sup); END_ENTITY;
        END_SCHEMA;
      EXP
    end

    let(:modern_source) do
      <<~EXP
        SCHEMA modern;
          TYPE colour = EXTENSIBLE ENUMERATION OF (red);
          END_TYPE;
          TYPE more = ENUMERATION BASED_ON colour WITH (blue);
          END_TYPE;
        END_SCHEMA;
      EXP
    end

    it "upgrades 1994 inline constraints to SUBTYPE_CONSTRAINT" do
      result = tool_json("migrate",
                         { "source" => legacy_source, "from" => "1994",
                           "to" => "2004" })
      aggregate_failures do
        expect(result["from"]).to eq("10303-11:1994")
        expect(result["to"]).to eq("10303-11:2004")
        expect(result["changed"]).to be(true)
        expect(result["complete"]).to be(true)
        expect(result["text"]).to include("SUBTYPE_CONSTRAINT")
        expect(result["diagnostics"]).to eq([])
      end
    end

    it "downgrades 2004 extensible types and reports semantic-loss warnings" do
      result = tool_json("migrate",
                         { "source" => modern_source, "from" => "2004",
                           "to" => "1994" })
      aggregate_failures do
        expect(result["complete"]).to be(true)
        expect(result["text"]).to include("ENUMERATION OF\n  (red,\n   blue);")
        expect(result["text"]).to include("TYPE more = colour;")
        expect(result["diagnostics"].map { |d| d["id"] })
          .to include("migration_enumeration_folded")
        expect(result["diagnostics"].first["severity"]).to eq("warning")
      end
    end

    it "returns diagnostics and complete=false for unsupported constructs" do
      result = tool_json("migrate",
                         { "source" => "SCHEMA bad; TYPE t = EXTENSIBLE SELECT; END_TYPE; END_SCHEMA;",
                           "from" => "2004", "to" => "1994" })
      aggregate_failures do
        expect(result["complete"]).to be(false)
        expect(result["text"]).to include("EXTENSIBLE SELECT")
        error = result["diagnostics"].find { |d| d["severity"] == "error" }
        expect(error).not_to be_nil
        expect(error["clause"]).to eq("8.4.2; Annex G G.2.4")
      end
    end

    it "validates from/to and the schema input" do
      aggregate_failures do
        expect(tool_error("migrate", { "source" => legacy_source }))
          .to include("provide from")
        expect(tool_error("migrate",
                          { "source" => legacy_source, "from" => "1984",
                            "to" => "2004" }))
          .to include("Invalid value '1984' for dialect")
        expect(tool_error("migrate", { "from" => "1994", "to" => "2004" }))
          .to include("provide source")
      end
    end

    it "migrates a schema file from path" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "legacy.exp")
        File.write(path, legacy_source)
        result = tool_json("migrate",
                           { "path" => path, "from" => "1994", "to" => "2004" })
        expect(result["complete"]).to be(true)
        expect(result["text"]).to include("SUBTYPE_CONSTRAINT")
      end
    end
  end
end
