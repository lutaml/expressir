# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "digest"
require "json"
require "tmpdir"
require "yaml"

RSpec.describe Expressir::HttpApi::App do
  include Expressir::HttpSpecHelper

  let(:schema) do
    <<~EXPRESS
      SCHEMA demo;
        ENTITY e;
          x : INTEGER;
        WHERE
          positive : x > 0;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end

  let(:population) do
    <<~P21
      ISO-10303-21;
      HEADER;
      FILE_NAME('demo.p21','2026-12-31T00:00:00',('a'),('o'),'p','s','z');
      FILE_SCHEMA(('DEMO'));
      ENDSEC;
      DATA;
      #1=E(5);
      ENDSEC;
      END-ISO-10303-21;
    P21
  end

  let(:revised_schema) do
    schema.sub("x : INTEGER;", "x : INTEGER;\n    y : STRING;")
  end

  let(:started) { start_http_server(handler: described_class.new) }
  let(:port) { started.server.port }

  after do
    stop_http_server(started)
  end

  it "serves GET /v1/health deterministically without wall-clock fields" do
    first = http_get(port, "/v1/health")
    second = http_get(port, "/v1/health")
    aggregate_failures do
      expect(first.status).to eq(200)
      expect(first.header("content-type")).to eq("application/json; charset=utf-8")
      expect(first.header("x-content-type-options")).to eq("nosniff")
      expect(first.header("connection")).to eq("close")
      expect(first.json).to eq(
        "status" => "ok",
        "service" => "expressir",
        "version" => Expressir::Version::VERSION,
      )
      expect(second.body).to eq(first.body)
    end
  end

  it "serves HEAD /v1/health with the headers and no body" do
    get = http_get(port, "/v1/health")
    head = http_head(port, "/v1/health")
    aggregate_failures do
      expect(head.status).to eq(200)
      expect(head.body).to eq("")
      expect(head.header("content-length")).to eq(get.body.bytesize.to_s)
    end
  end

  it "serves the committed OpenAPI 3.1 document at GET /openapi.json" do
    result = http_get(port, "/openapi.json")
    committed = YAML.safe_load_file("docs/openapi.yaml")
    aggregate_failures do
      expect(result.status).to eq(200)
      expect(result.header("content-type")).to eq("application/json; charset=utf-8")
      expect(result.json).to eq(committed)
      expect(result.json["openapi"]).to start_with("3.1")
      expect(result.json["paths"].keys).to match_array(described_class::PATHS)
    end
  end

  it "parses a schema into an inventory and a model wire through POST /v1/parse" do
    inventory = http_post(port, "/v1/parse", { "source" => schema })
    wire = http_post(port, "/v1/parse", { "source" => schema, "format" => "wire" })
    aggregate_failures do
      expect(inventory.status).to eq(200)
      body = inventory.json
      expect(body["format"]).to eq("inventory")
      expect(body.dig("schemas", 0, "id")).to eq("demo")
      expect(body.dig("schemas", 0, "declarations", "entities")).to eq(["e"])
      expect(body.dig("totals", "entities")).to eq(1)
      expect(wire.status).to eq(200)
      expect(wire.json["format"]).to eq("wire")
      expect(wire.json["schemas"]).to eq(["demo"])
      expect(wire.json.dig("wire", "schemas", 0, "id")).to eq("demo")
    end
  end

  it "reads schemas from server-side paths and path lists" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "demo.exp")
      File.binwrite(path, schema)
      by_path = http_post(port, "/v1/parse", { "path" => path })
      by_paths = http_post(port, "/v1/parse", { "paths" => [path] })
      aggregate_failures do
        expect(by_path.status).to eq(200)
        expect(by_path.json.dig("schemas", 0, "id")).to eq("demo")
        expect(by_paths.status).to eq(200)
        expect(by_paths.json.dig("schemas", 0, "id")).to eq("demo")
      end
    end
  end

  it "runs the semantic checker through POST /v1/check" do
    result = http_post(port, "/v1/check", { "source" => schema })
    aggregate_failures do
      expect(result.status).to eq(200)
      body = result.json
      expect(body["valid"]).to be(true)
      expect(body["errors"]).to eq([])
      expect(body["warnings"]).to be_an(Array)
      expect(body["notes"].map { |note| note["id"] }).to include("check_where_name_pattern")
    end
  end

  it "formats source and a model wire through POST /v1/format" do
    wire = http_post(port, "/v1/parse", { "source" => schema, "format" => "wire" }).json["wire"]
    from_source = http_post(port, "/v1/format",
                            { "source" => schema, "no_remarks" => true })
    from_wire = http_post(port, "/v1/format", { "wire" => wire })
    aggregate_failures do
      expect(from_source.status).to eq(200)
      expect(from_source.json["format"]).to eq("express")
      expect(from_source.json["text"]).to include("SCHEMA demo;")
      expect(from_source.json["text"]).to include("positive: x > 0;")
      expect(from_source.json["no_remarks"]).to be(true)
      expect(from_wire.status).to eq(200)
      expect(from_wire.json["text"]).to include("SCHEMA demo;")
    end
  end

  it "evaluates an expression through POST /v1/evaluate" do
    result = http_post(port, "/v1/evaluate",
                       { "kind" => "expression", "expression" => "1 + 2" })
    aggregate_failures do
      expect(result.status).to eq(200)
      expect(result.json).to eq("kind" => "expression", "value" => 3)
    end
  end

  it "validates populations in exchange, semantic and typing modes" do
    exchange = http_post(port, "/v1/validate", {
                           "schema_source" => schema,
                           "population_source" => population,
                         })
    semantic = http_post(port, "/v1/validate", {
                           "mode" => "semantic",
                           "schema_source" => schema,
                           "population_source" => population,
                         })
    failing = http_post(port, "/v1/validate", {
                          "mode" => "semantic",
                          "schema_source" => schema,
                          "population_source" => population.sub("#1=E(5);", "#1=E(-5);"),
                        })
    typing = http_post(port, "/v1/validate", {
                         "mode" => "typing",
                         "schema_source" => schema,
                         "population_source" => population,
                       })
    aggregate_failures do
      expect(exchange.status).to eq(200)
      expect(exchange.json).to eq(
        "valid" => true, "errors" => [], "warnings" => [], "notes" => [],
      )
      expect(semantic.status).to eq(200)
      expect(semantic.json).to eq("valid" => true, "findings" => [])
      expect(failing.status).to eq(200)
      expect(failing.json["valid"]).to be(false)
      expect(failing.json.dig("findings", 0, "rule_id")).to eq("positive")
      expect(failing.json.dig("findings", 0, "instance")).to eq("#1")
      expect(typing.status).to eq(200)
      expect(typing.json["valid"]).to be(true)
      expect(typing.json.dig("instances", 0, "entities")).to eq(["e"])
    end
  end

  it "compares schemas through POST /v1/compare" do
    result = http_post(port, "/v1/compare", {
                         "base_source" => schema,
                         "revised_source" => revised_schema,
                         "patch" => true,
                       })
    aggregate_failures do
      expect(result.status).to eq(200)
      body = result.json
      expect(body["base"]).to eq("demo")
      expect(body["revised"]).to eq("demo")
      expect(body["counts"]).to include("added" => 1)
      paths = body["deltas"].map { |delta| delta["path"] }
      expect(paths).to include("demo.e.y")
      expect(body["patch"]).to include("PATCH_SCHEMA")
    end
  end

  it "renders interop documents through POST /v1/interop" do
    json_schema = http_post(port, "/v1/interop",
                            { "source" => schema, "format" => "json_schema" })
    dim = http_post(port, "/v1/interop",
                    { "source" => schema, "format" => "expressg_dim" })
    aggregate_failures do
      expect(json_schema.status).to eq(200)
      expect(json_schema.json["format"]).to eq("json_schema")
      expect(json_schema.json.dig("document", "$schema")).to include("json-schema.org")
      expect(dim.status).to eq(200)
      expect(dim.json["format"]).to eq("expressg_dim")
      expect(dim.json.dig("document", "dim")).to eq("0.2")
      expect(dim.json.dig("document", "notation")).to eq("express-g")
    end
  end

  it "renders the EXPRESS-G SVG through POST /v1/interop when etassia " \
     "renders DIM 0.2" do
    svg = http_post(port, "/v1/interop",
                    { "source" => schema, "format" => "expressg" })
    unless svg.status == 200
      message = svg.json.dig("error", "message").to_s
      skip "etassia DIM 0.2 renderer not available: #{message}"
    end
    expect(svg.json["document"]).to start_with("<svg")
  end

  it "derives a P28 XML Schema through POST /v1/p28" do
    result = http_post(port, "/v1/p28",
                       { "operation" => "xsd", "schema_source" => schema })
    aggregate_failures do
      expect(result.status).to eq(200)
      expect(result.json["operation"]).to eq("xsd")
      expect(result.json["schema"]).to eq("demo")
      expect(result.json["xml"]).to include("<xs:schema")
    end
  end

  it "returns the schema inventory through POST /v1/schema/inventory" do
    result = http_post(port, "/v1/schema/inventory", { "source" => schema })
    aggregate_failures do
      expect(result.status).to eq(200)
      expect(result.json.dig("schemas", 0, "id")).to eq("demo")
      expect(result.json.dig("totals", "entities")).to eq(1)
      expect(result.json).not_to have_key("format")
    end
  end

  it "emits a deterministic canonical receipt through POST /v1/receipt" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "demo.exp")
      File.binwrite(path, schema)
      first = http_post(port, "/v1/receipt", { "paths" => [path] })
      second = http_post(port, "/v1/receipt", { "path" => path })
      by_helper = Expressir::ValidationReceipt.generate([path], timestamp: false)
      stamped = http_post(port, "/v1/receipt",
                          { "paths" => [path], "timestamp" => true })
      aggregate_failures do
        expect(first.status).to eq(200)
        expect(first.header("content-type")).to eq("application/json; charset=utf-8")
        expect(first.body).to eq(by_helper)
        expect(second.body).to eq(first.body)
        receipt = first.json
        expect(receipt["receipt_version"]).to eq(1)
        expect(receipt["receipt_digest"]).to be_a(String)
        expect(receipt).not_to have_key("generated_at")
        expect(receipt.dig("files", 0, "sha256"))
          .to eq(Digest::SHA256.hexdigest(File.binread(path)))
        expect(receipt.dig("files", 0, "bytes")).to eq(schema.bytesize)
        expect(stamped.status).to eq(200)
        expect(stamped.json["generated_at"]).to be_a(String)
      end
    end
  end

  it "returns structured errors with HTTP status codes" do
    malformed = http_post(port, "/v1/parse", "{not json")
    not_object = http_post(port, "/v1/parse", "[1, 2]")
    missing_input = http_post(port, "/v1/parse", {})
    broken = http_post(port, "/v1/parse", { "source" => "$$$ not express" })
    bad_format = http_post(port, "/v1/parse",
                           { "source" => schema, "format" => "yaml" })
    bad_mode = http_post(port, "/v1/validate", { "mode" => "strict" })
    bad_dialect = http_post(port, "/v1/check",
                            { "source" => schema, "dialect" => "2010" })
    unknown = http_get(port, "/v1/nope")
    wrong_method = http_get(port, "/v1/parse")
    wrong_media = http_post(port, "/v1/parse", JSON.generate("source" => schema),
                            headers: { "Content-Type" => "text/plain" })
    aggregate_failures do
      expect(malformed.status).to eq(400)
      expect(malformed.json.dig("error", "code")).to eq("invalid_json")
      expect(not_object.status).to eq(400)
      expect(not_object.json.dig("error", "code")).to eq("invalid_request")
      expect(missing_input.status).to eq(400)
      expect(missing_input.json.dig("error", "code")).to eq("invalid_input")
      expect(missing_input.json.dig("error", "type")).to eq("Expressir::Mcp::ToolError")
      expect(broken.status).to eq(422)
      expect(broken.json.dig("error", "code")).to eq("engine_error")
      expect(broken.json.dig("error", "type")).to include("Expressir::Express::Error")
      expect(bad_format.status).to eq(400)
      expect(bad_format.json.dig("error", "code")).to eq("invalid_input")
      expect(bad_mode.status).to eq(400)
      expect(bad_mode.json.dig("error", "message")).to include("exchange, semantic, typing")
      expect(bad_dialect.status).to eq(400)
      expect(bad_dialect.json.dig("error", "code")).to eq("invalid_input")
      expect(unknown.status).to eq(404)
      expect(unknown.json.dig("error", "code")).to eq("not_found")
      expect(wrong_method.status).to eq(405)
      expect(wrong_method.header("allow")).to eq("POST")
      expect(wrong_method.json.dig("error", "code")).to eq("method_not_allowed")
      expect(wrong_media.status).to eq(415)
      expect(wrong_media.json.dig("error", "code")).to eq("unsupported_media_type")
    end
  end

  it "validates receipt request fields" do
    missing = http_post(port, "/v1/receipt", {})
    wrong_type = http_post(port, "/v1/receipt", { "paths" => "demo.exp" })
    bad_timestamp = http_post(port, "/v1/receipt",
                              { "paths" => ["demo.exp"], "timestamp" => "yes" })
    missing_file = http_post(port, "/v1/receipt",
                             { "paths" => ["/no/such/file.exp"] })
    aggregate_failures do
      expect(missing.status).to eq(400)
      expect(missing.json.dig("error", "code")).to eq("invalid_input")
      expect(wrong_type.status).to eq(400)
      expect(wrong_type.json.dig("error", "code")).to eq("invalid_input")
      expect(bad_timestamp.status).to eq(400)
      expect(bad_timestamp.json.dig("error", "message")).to include("timestamp")
      expect(missing_file.status).to eq(400)
      expect(missing_file.json.dig("error", "code")).to eq("invalid_input")
    end
  end

  it "emits inline-source receipts byte-identical to local file receipts" do
    invalid_schema = <<~EXPRESS
      SCHEMA schema_with_unresolved_use;
        USE FROM nonexistent_schema (some_entity);

        ENTITY my_entity;
          name : STRING;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
    Dir.mktmpdir do |dir|
      valid_expected = Dir.chdir(dir) do
        File.binwrite("demo.exp", schema)
        Expressir::ValidationReceipt.generate(["demo.exp"], timestamp: false)
      end
      invalid_expected = Dir.chdir(dir) do
        File.binwrite("broken.exp", invalid_schema)
        Expressir::ValidationReceipt.generate(["broken.exp"], timestamp: false)
      end
      valid = http_post(port, "/v1/receipt", {
                          "sources" => [{ "path" => "demo.exp", "source" => schema }],
                        })
      repeat = http_post(port, "/v1/receipt", {
                           "sources" => [{ "path" => "demo.exp", "source" => schema }],
                         })
      invalid = http_post(port, "/v1/receipt", {
                            "sources" => [{ "path" => "broken.exp",
                                            "source" => invalid_schema }],
                          })
      aggregate_failures do
        expect(valid.status).to eq(200)
        expect(valid.body).to eq(valid_expected)
        expect(repeat.body).to eq(valid.body)
        expect(invalid.status).to eq(200)
        expect(invalid.body).to eq(invalid_expected)
        expect(invalid.json.dig("summary", "ok")).to be(false)
        expect(invalid.json.dig("findings", 0, "id")).to eq("check_unresolved_ref")
        expect(invalid.json.dig("findings", 0, "clause")).to eq("10.2, 12.7.1")
        expect(invalid.json.dig("files", 0, "path")).to eq("broken.exp")
      end
    end
  end

  it "labels inline receipt sources with default paths and sorts them" do
    second = "SCHEMA second; END_SCHEMA;"
    first = "SCHEMA first; END_SCHEMA;"
    result = http_post(port, "/v1/receipt", {
                         "sources" => [{ "source" => second },
                                       { "source" => first, "path" => "zeta.exp" }],
                       })
    aggregate_failures do
      expect(result.status).to eq(200)
      expect(result.json["files"].map { |file| file["path"] })
        .to eq(["source-1.exp", "zeta.exp"])
      expect(result.json["findings"]).to eq([])
    end
  end

  it "validates inline receipt source fields" do
    both = http_post(port, "/v1/receipt", {
                       "paths" => ["demo.exp"],
                       "sources" => [{ "source" => schema }],
                     })
    empty = http_post(port, "/v1/receipt", { "sources" => [] })
    not_array = http_post(port, "/v1/receipt", { "sources" => "demo.exp" })
    missing_source = http_post(port, "/v1/receipt",
                               { "sources" => [{ "path" => "demo.exp" }] })
    absolute = http_post(port, "/v1/receipt", {
                           "sources" => [{ "path" => "/etc/demo.exp", "source" => schema }],
                         })
    traversal = http_post(port, "/v1/receipt", {
                            "sources" => [{ "path" => "../demo.exp", "source" => schema }],
                          })
    duplicate = http_post(port, "/v1/receipt", {
                            "sources" => [{ "path" => "demo.exp", "source" => schema },
                                          { "path" => "demo.exp", "source" => schema }],
                          })
    aggregate_failures do
      expect(both.status).to eq(400)
      expect(both.json.dig("error", "message")).to include("not both")
      expect(empty.status).to eq(400)
      expect(empty.json.dig("error", "message")).to include("non-empty array")
      expect(not_array.status).to eq(400)
      expect(missing_source.status).to eq(400)
      expect(missing_source.json.dig("error", "message")).to include("source")
      expect(absolute.status).to eq(400)
      expect(absolute.json.dig("error", "message")).to include("relative")
      expect(traversal.status).to eq(400)
      expect(traversal.json.dig("error", "message")).to include("normalized")
      expect(duplicate.status).to eq(400)
      expect(duplicate.json.dig("error", "message")).to include("duplicate")
    end
  end

  it "returns a deterministic SARIF 2.1.0 report through POST /v1/check" do
    bad_schema = <<~EXPRESS
      SCHEMA bad;
        ENTITY e;
          items : LIST [5:2] OF STRING;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
    Dir.mktmpdir do |dir|
      expected = Dir.chdir(dir) do
        File.binwrite("bad.exp", bad_schema)
        repository = Expressir::Express::Parser.from_files(["bad.exp"])
        result = Expressir::Express::Checker.new(repository).check
        Expressir::Express::CheckSarif.new(repository, result.notes).to_h
      end
      response = http_post(port, "/v1/check", {
                             "source" => bad_schema, "format" => "sarif",
                             "artifact_path" => "bad.exp"
                           })
      again = http_post(port, "/v1/check", {
                          "source" => bad_schema, "format" => "sarif",
                          "artifact_path" => "bad.exp"
                        })
      plain = http_post(port, "/v1/check", { "source" => bad_schema })
      aggregate_failures do
        expect(response.status).to eq(200)
        expect(response.header("content-type"))
          .to eq("application/sarif+json; charset=utf-8")
        expect(response.json).to eq(expected)
        expect(again.body).to eq(response.body)
        expect(response.json.dig("runs", 0, "results").map { |r| r["ruleId"] })
          .to include("check_agg_type")
        expect(response.json.dig("runs", 0, "results", 0, "locations", 0,
                                 "physicalLocation", "artifactLocation", "uri"))
          .to eq("bad.exp")
        expect(plain.status).to eq(200)
        expect(plain.header("content-type"))
          .to eq("application/json; charset=utf-8")
        expect(plain.json["valid"]).to be(false)
      end
    end
  end

  it "defaults the SARIF artifact URI to the schema id and validates check options" do
    bad_schema = "SCHEMA bad; ENTITY e; items : LIST [5:2] OF STRING; END_ENTITY; END_SCHEMA;"
    sarif = http_post(port, "/v1/check",
                      { "source" => bad_schema, "format" => "sarif" })
    bad_format = http_post(port, "/v1/check",
                           { "source" => schema, "format" => "xml" })
    stray_artifact = http_post(port, "/v1/check", {
                                 "source" => schema, "artifact_path" => "demo.exp"
                               })
    path_artifact = http_post(port, "/v1/check", {
                                "path" => "demo.exp", "format" => "sarif",
                                "artifact_path" => "demo.exp"
                              })
    empty_artifact = http_post(port, "/v1/check", {
                                 "source" => schema, "format" => "sarif",
                                 "artifact_path" => ""
                               })
    aggregate_failures do
      expect(sarif.status).to eq(200)
      expect(sarif.json.dig("runs", 0, "results", 0, "locations", 0,
                            "physicalLocation", "artifactLocation", "uri"))
        .to eq("bad.exp")
      expect(bad_format.status).to eq(400)
      expect(bad_format.json.dig("error", "message")).to include("json, sarif")
      expect(stray_artifact.status).to eq(400)
      expect(stray_artifact.json.dig("error", "message"))
        .to include("requires format sarif")
      expect(path_artifact.status).to eq(400)
      expect(path_artifact.json.dig("error", "message"))
        .to include("requires source")
      expect(empty_artifact.status).to eq(400)
      expect(empty_artifact.json.dig("error", "message"))
        .to include("artifact_path")
    end
  end
end
