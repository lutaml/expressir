# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "json"
require "yaml"

RSpec.describe "OpenAPI 3.1 contract" do # rubocop:disable RSpec/DescribeClass
  let(:document) { YAML.safe_load_file("docs/openapi.yaml") }
  let(:paths) { document["paths"] }
  let(:operations) { %w[get put post delete patch options head] }

  def resolve_ref(doc, ref)
    return nil unless ref.is_a?(String) && ref.start_with?("#/")

    current = doc
    ref.delete_prefix("#/").split("/").each do |raw|
      key = raw.gsub("~1", "/").gsub("~0", "~")
      return nil unless current.is_a?(Hash) && current.key?(key)

      current = current[key]
    end
    current
  end

  def collect_refs(node, found = [])
    case node
    when Hash
      node.each do |key, value|
        if key == "$ref" && value.is_a?(String)
          found << value
        else
          collect_refs(value, found)
        end
      end
    when Array
      node.each { |item| collect_refs(item, found) }
    end
    found
  end

  def request_schema(path)
    schema = paths.dig(path, "post", "requestBody", "content",
                       "application/json", "schema")
    schema["$ref"] ? resolve_ref(document, schema["$ref"]) : schema
  end

  it "is a valid OpenAPI 3.1 document covering every app route" do
    aggregate_failures do
      expect(document["openapi"]).to start_with("3.1")
      expect(document.dig("info", "title")).to eq("Expressir HTTP API")
      expect(document.dig("info", "version")).to be_a(String)
      expect(document.dig("info", "description")).to include("expressir serve")
      expect(document["servers"]).to be_an(Array)
      expect(document["servers"].first["url"]).to eq("http://127.0.0.1:8080")
      expect(paths.keys).to match_array(Expressir::HttpApi::App::PATHS)
    end
  end

  it "gives every operation an operationId, summary and responses" do
    ids = []
    paths.each do |path, item|
      methods = item.keys & operations
      expect(methods).not_to be_empty, "#{path} declares no operation"

      methods.each do |method|
        operation = item[method]
        ids << operation["operationId"]
        aggregate_failures "#{method.upcase} #{path}" do
          expect(operation["operationId"]).to be_a(String)
          expect(operation["operationId"]).not_to be_empty
          expect(operation["summary"]).to be_a(String)
          expect(operation["summary"]).not_to be_empty
          expect(operation["responses"]).to be_a(Hash)
          expect(operation["responses"]).to have_key("200")
          expect(operation.dig("responses", "200", "description")).to be_a(String)
          expect(operation.dig("responses", "200", "content",
                               "application/json", "schema")).to be_a(Hash)
          next unless method == "post"

          schema = request_schema(path)
          expect(operation.dig("requestBody", "required")).to be(true)
          expect(schema).to be_a(Hash)
          expect(schema["properties"]).to be_a(Hash)
        end
      end
    end
    aggregate_failures do
      expect(ids).not_to be_empty
      expect(ids.uniq.size).to eq(ids.size)
    end
  end

  it "resolves every internal $ref" do
    refs = collect_refs(document)
    aggregate_failures do
      expect(refs).not_to be_empty
      refs.uniq.each do |ref|
        expect(resolve_ref(document, ref)).not_to be_nil, "unresolved #{ref}"
      end
    end
  end

  it "declares the bearer security scheme and leaves health public" do
    scheme = document.dig("components", "securitySchemes", "bearerAuth")
    aggregate_failures do
      expect(scheme["type"]).to eq("http")
      expect(scheme["scheme"]).to eq("bearer")
      expect(paths.dig("/v1/health", "get", "security")).to eq([])
      expect(paths.dig("/v1/health", "get", "responses", "200", "content",
                       "application/json", "schema", "$ref"))
        .to eq("#/components/schemas/HealthResponse")
    end
  end

  it "mirrors every property of the MCP tool schemas it exposes" do
    registry = Expressir::Mcp::ToolRegistry.new
    aggregate_failures do
      Expressir::HttpApi::App::TOOL_ROUTES.each do |path, tool_name|
        tool_props = registry.tool(tool_name).input_schema["properties"].keys
        schema_props = request_schema(path)["properties"].keys
        expect(schema_props).to match_array(tool_props),
                                "schema drift for #{path} (#{tool_name})"
      end

      validate_tools = Expressir::HttpApi::App::VALIDATE_MODES.values
      validate_props = validate_tools.flat_map do |tool_name|
        registry.tool(tool_name).input_schema["properties"].keys
      end.uniq
      expect(request_schema("/v1/validate")["properties"].keys)
        .to match_array(validate_props + ["mode"])

      expect(request_schema("/v1/receipt")["properties"].keys)
        .to match_array(%w[paths path sources dialect timestamp sign_key])
    end
  end

  it "documents the hosted validation additions" do
    check_request = request_schema("/v1/check")
    receipt_request = request_schema("/v1/receipt")
    check_operation = paths.dig("/v1/check", "post")
    sarif_content = check_operation.dig("responses", "200", "content",
                                        "application/sarif+json", "schema")
    rate_limited = document.dig("components", "responses", "TooManyRequests")
    aggregate_failures do
      expect(check_request["properties"]["format"]["enum"]).to eq(%w[json sarif])
      expect(check_request["properties"]).to have_key("artifact_path")
      expect(sarif_content["$ref"]).to eq("#/components/schemas/SarifReport")
      expect(receipt_request["properties"]["sources"]["type"]).to eq("array")
      expect(receipt_request["anyOf"]).to include("required" => ["sources"])
      expect(rate_limited["content"]["application/json"]["schema"]["$ref"])
        .to eq("#/components/schemas/ErrorResponse")
      expect(rate_limited["headers"].keys)
        .to include("Retry-After", "RateLimit-Limit", "RateLimit-Remaining",
                    "RateLimit-Reset")
      expect(document.dig("info", "description"))
        .to include("Hosted validation", "sources", "sarif", "X-Expressir-Tenant")
      paths.each_value do |item|
        item.each_value do |operation|
          next unless operation.is_a?(Hash) && operation["responses"]

          expect(operation["responses"]).to have_key("429")
        end
      end
    end
  end

  it "loads through Expressir::HttpApi::OpenApi and serializes deterministically" do
    api = Expressir::HttpApi::OpenApi.load
    first = api.to_json
    second = api.to_json
    aggregate_failures do
      expect(JSON.parse(first)).to eq(document)
      expect(second).to eq(first)
      expect(api.document["openapi"]).to eq("3.1.0")
    end
  end
end
