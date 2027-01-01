# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "json"
require "yaml"

RSpec.describe "Agent packaging" do # rubocop:disable RSpec/DescribeClass
  it "ships MCP registry metadata in server.json per the registry schema" do
    server = JSON.parse(File.read("server.json"))
    package = server["packages"].first
    aggregate_failures do
      expect(server["$schema"])
        .to eq("https://static.modelcontextprotocol.io/schemas/2025-12-11/server.schema.json")
      expect(server["name"]).to eq("io.github.expressir/expressir")
      expect(server["name"]).to match(%r{\A[a-zA-Z0-9.-]+/[a-zA-Z0-9._-]+\z})
      expect(server["title"]).to eq("Expressir")
      expect(server["description"]).to be_a(String)
      expect(server["description"].length).to be_between(1, 100)
      expect(server["version"]).to match(/\A\d+\.\d+\.\d+\z/)
      expect(server["websiteUrl"]).to eq("https://www.expressir.org")
      expect(server.dig("repository", "url"))
        .to eq("https://github.com/expressir/expressir")
      expect(server.dig("repository", "source")).to eq("github")
      expect(server.dig("repository", "id")).to match(/\A\d+\z/)
      expect(server["packages"]).to be_an(Array)
      expect(package["registryType"]).to eq("rubygems")
      expect(package["registryBaseUrl"]).to eq("https://rubygems.org")
      expect(package["identifier"]).to eq("expressir")
      expect(package["version"]).to match(/\A\d+\.\d+\.\d+\z/)
      expect(package["transport"]).to eq("type" => "stdio")
    end
  end

  it "ships a .mcp.json example for the stdio server" do
    config = JSON.parse(File.read("examples/mcp.json"))
    aggregate_failures do
      expect(config.dig("mcpServers", "expressir")).to eq(
        "command" => "expressir", "args" => ["mcp"],
      )
    end
  end

  it "ships the agent skill with frontmatter, references and examples" do
    text = File.read("skills/expressir/SKILL.md")
    match = text.match(/\A---\n(.*?)\n---\n/m)
    expect(match).not_to be_nil
    frontmatter = YAML.safe_load(match[1])
    aggregate_failures do
      expect(frontmatter["name"]).to eq("expressir")
      expect(frontmatter["description"]).to include("EXPRESS")
      expect(frontmatter["description"]).to include("HTTP")
      expect(frontmatter["license"]).to eq("BSD-2-Clause")
      expect(text).to include("/v1/parse", "/v1/check", "/v1/validate",
                              "/v1/receipt", "expressir mcp --http",
                              "expressir serve", "server.json")
    end
    %w[references/http-api.md references/mcp.md examples/demo.exp
       examples/demo.p21].each do |relative|
      expect(File.file?(File.join("skills/expressir", relative)))
        .to be(true), "missing #{relative}"
    end
  end

  it "ships a demo schema and population that validate together" do
    schema_path = "skills/expressir/examples/demo.exp"
    population_path = "skills/expressir/examples/demo.p21"
    model = Expressir::Express::Parser.from_file(schema_path)
    schema = model.schemas.first
    population = Expressir::P21::Parser.parse_file(population_path)
    notes = Expressir::P21::Validator.validate(population, schema)
    aggregate_failures do
      expect(schema.id).to eq("demo")
      expect(Expressir::P21::Validator.valid?(notes)).to be(true)
    end
  end

  it "documents the service tier in README and the CLI guides" do
    aggregate_failures do
      expect(File.read("README.adoc")).to include("expressir serve")
      expect(File.read("README.adoc")).to include("--token-env")
      expect(File.read("README.adoc")).to include("Hosted validation service")
      expect(File.read("docs/_guides/cli/http-api.adoc"))
        .to include("expressir mcp --http", "OpenAPI 3.1", "Security")
      expect(File.read("docs/_guides/cli/hosted-validation.adoc"))
        .to include("Dockerfile", "rate_limit", "sources",
                    "X-Expressir-Tenant", "deploy/smoke.rb")
      expect(File.read("docs/_guides/cli/mcp-server.adoc"))
        .to include("Streamable HTTP", "2025-11-25")
      expect(File.read("docs/_guides/index.adoc"))
        .to include("cli/http-api.html", "cli/hosted-validation.html")
      expect(File.read("docs/openapi.yaml")).to include("openapi: 3.1.0")
    end
  end
end
