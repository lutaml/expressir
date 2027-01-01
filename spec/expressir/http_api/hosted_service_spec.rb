# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "json"
require "thor"
require "tmpdir"

RSpec.describe "Hosted validation service" do # rubocop:disable RSpec/DescribeClass
  include Expressir::HttpSpecHelper

  around do |example|
    keys = %w[
      EXPRESSIR_SERVE_CONFIG EXPRESSIR_HTTP_TOKEN EXPRESSIR_TOKEN_ALPHA
      EXPRESSIR_TEST_TOKEN
    ]
    saved = keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    keys.each { |key| ENV.delete(key) }
    example.run
  ensure
    keys.each do |key|
      saved[key].nil? ? ENV.delete(key) : ENV[key] = saved[key]
    end
  end

  let(:valid_schema) do
    <<~EXPRESS
      SCHEMA demo;
        ENTITY e;
          x : INTEGER;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end

  let(:invalid_schema) do
    <<~EXPRESS
      SCHEMA schema_with_unresolved_use;
        USE FROM nonexistent_schema (some_entity);

        ENTITY my_entity;
          name : STRING;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end

  let(:population_schema) do
    <<~EXPRESS
      SCHEMA pop_demo;
        ENTITY e;
          x : INTEGER;
        WHERE
          WR1 : x > 0;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end

  let(:valid_population) { population("#1=E(5);") }
  let(:invalid_exchange_population) { population("#1=E('oops');") }
  let(:invalid_semantic_population) { population("#1=E(-5);") }
  let(:invalid_typing_population) { population("#1=NOPE(5);") }

  def alpha_headers
    { "Authorization" => "Bearer alpha-secret" }
  end

  def beta_headers
    { "Authorization" => "Bearer beta-secret" }
  end

  def population(instance)
    "ISO-10303-21;\nHEADER;\n" \
      "FILE_NAME('demo.p21','2026-12-31T00:00:00',('a'),('o'),'p','s','z');\n" \
      "FILE_SCHEMA(('POP_DEMO'));\nENDSEC;\nDATA;\n#{instance}\nENDSEC;\n" \
      "END-ISO-10303-21;\n"
  end

  def with_bound_server(server)
    server.bind
    thread = Thread.new { server.serve }
    yield server.port
  ensure
    server.stop
    thread&.join(5)
  end

  def write_hosted_config(dir, rate_limit: nil, port: 0, max_body: 65_536)
    beta_token = File.join(dir, "beta.token")
    File.write(beta_token, "beta-secret\n")
    text = <<~YAML
      hosted: true
      server:
        host: 127.0.0.1
        port: #{port}
        max_body: #{max_body}
        timeout: 30
      auth:
        tokens:
          - tenant: alpha
            token_env: EXPRESSIR_TOKEN_ALPHA
          - tenant: beta
            token_file: #{beta_token}
    YAML
    if rate_limit
      text += <<~YAML
        rate_limit:
          requests: #{rate_limit.fetch(:requests)}
          window_seconds: #{rate_limit.fetch(:window_seconds)}
      YAML
    end
    path = File.join(dir, "service.yml")
    File.write(path, text)
    path
  end

  def hosted_server(dir, **options)
    ENV["EXPRESSIR_TOKEN_ALPHA"] = "alpha-secret"
    path = write_hosted_config(dir, **options)
    Expressir::Commands::Serve.new({ "config" => path }).build_server
  end

  def local_post(app, path, payload)
    request = Expressir::HttpApi::Request.new(
      method: "POST", path: path,
      headers: { "content-type" => "application/json" },
      body: JSON.generate(payload)
    )
    app.call(request)
  end

  def local_sarif(dir, name, source)
    Dir.chdir(dir) do
      File.binwrite(name, source)
      repository = Expressir::Express::Parser.from_files([name])
      result = Expressir::Express::Checker.new(repository).check
      Expressir::Express::CheckSarif.new(repository, result.notes).to_h
    end
  end

  it "loads the config file and authenticates tenants from its token map" do
    Dir.mktmpdir do |dir|
      ENV["EXPRESSIR_HTTP_TOKEN"] = "env-token"
      server = hosted_server(dir)
      aggregate_failures do
        expect(server.host).to eq("127.0.0.1")
        expect(server.port).to eq(0)
        expect(server.max_body).to eq(65_536)
      end
      with_bound_server(server) do |port|
        health = http_get(port, "/v1/health")
        missing = http_get(port, "/openapi.json")
        alpha = http_get(port, "/openapi.json", headers: alpha_headers)
        beta = http_get(port, "/openapi.json", headers: beta_headers)
        env_token = http_get(port, "/openapi.json",
                             headers: { "Authorization" => "Bearer env-token" })
        wrong = http_get(port, "/openapi.json",
                         headers: { "Authorization" => "Bearer nope" })
        aggregate_failures do
          expect(health.status).to eq(200)
          expect(health.header("x-expressir-tenant")).to be_nil
          expect(missing.status).to eq(401)
          expect(missing.header("www-authenticate")).to eq("Bearer")
          expect(missing.json.dig("error", "code")).to eq("unauthorized")
          expect(alpha.status).to eq(200)
          expect(alpha.header("x-expressir-tenant")).to eq("alpha")
          expect(beta.status).to eq(200)
          expect(beta.header("x-expressir-tenant")).to eq("beta")
          expect(env_token.status).to eq(401)
          expect(wrong.status).to eq(401)
        end
      end
    end
  end

  it "rejects server-side path inputs in hosted mode but accepts inline content" do
    Dir.mktmpdir do |dir|
      fixture = File.expand_path(
        "../../fixtures/schemas/schema_with_unresolved_use.exp", __dir__
      )
      server = hosted_server(dir)
      with_bound_server(server) do |port|
        check_path = http_post(port, "/v1/check", { "path" => fixture },
                               headers: alpha_headers)
        parse_paths = http_post(port, "/v1/parse", { "paths" => [fixture] },
                                headers: alpha_headers)
        receipt_paths = http_post(port, "/v1/receipt",
                                  { "paths" => [fixture] },
                                  headers: alpha_headers)
        receipt_path = http_post(port, "/v1/receipt",
                                 { "path" => fixture },
                                 headers: alpha_headers)
        check_manifest = http_post(port, "/v1/check",
                                   { "source" => valid_schema,
                                     "manifest" => fixture },
                                   headers: alpha_headers)
        compare_path = http_post(port, "/v1/compare",
                                 { "base_path" => fixture,
                                   "revised_source" => valid_schema },
                                 headers: alpha_headers)
        check_inline = http_post(port, "/v1/check",
                                 { "source" => valid_schema },
                                 headers: alpha_headers)
        sarif_inline = http_post(port, "/v1/check", {
                                   "source" => invalid_schema,
                                   "format" => "sarif",
                                   "artifact_path" => "schemas/demo.exp",
                                 }, headers: alpha_headers)
        validate_inline = http_post(port, "/v1/validate", {
                                      "mode" => "semantic",
                                      "schema_source" => population_schema,
                                      "population_source" => invalid_semantic_population,
                                    }, headers: alpha_headers)
        receipt_inline = http_post(port, "/v1/receipt", {
                                     "sources" => [{ "path" => "demo.exp",
                                                     "source" => valid_schema }],
                                   }, headers: alpha_headers)
        aggregate_failures do
          [check_path, parse_paths, receipt_paths, receipt_path,
           check_manifest, compare_path].each do |result|
            expect(result.status).to eq(400)
            expect(result.json.dig("error", "code")).to eq("invalid_input")
            expect(result.json.dig("error", "message")).to include("hosted")
          end
          expect(check_inline.status).to eq(200)
          expect(check_inline.json["valid"]).to be(true)
          expect(sarif_inline.status).to eq(200)
          expect(sarif_inline.header("content-type"))
            .to eq("application/sarif+json; charset=utf-8")
          expect(sarif_inline.json.dig("runs", 0, "results", 0, "locations", 0,
                                       "physicalLocation", "artifactLocation",
                                       "uri"))
            .to eq("schemas/demo.exp")
          expect(sarif_inline.header("x-expressir-tenant")).to eq("alpha")
          expect(validate_inline.status).to eq(200)
          expect(validate_inline.json["valid"]).to be(false)
          expect(receipt_inline.status).to eq(200)
          expect(receipt_inline.json["receipt_version"]).to eq(1)
        end
      end
    end
  end

  it "enforces per-tenant rate limits and answers 429 with retry headers" do
    Dir.mktmpdir do |dir|
      server = hosted_server(dir,
                             rate_limit: { requests: 2, window_seconds: 60 })
      payload = { "source" => valid_schema }
      with_bound_server(server) do |port|
        first = http_post(port, "/v1/check", payload, headers: alpha_headers)
        second = http_post(port, "/v1/check", payload, headers: alpha_headers)
        third = http_post(port, "/v1/check", payload, headers: alpha_headers)
        beta = http_post(port, "/v1/check", payload, headers: beta_headers)
        health_one = http_get(port, "/v1/health")
        health_two = http_get(port, "/v1/health")
        health_three = http_get(port, "/v1/health")
        aggregate_failures do
          expect(first.status).to eq(200)
          expect(first.header("ratelimit-limit")).to eq("2")
          expect(first.header("ratelimit-remaining")).to eq("1")
          expect(first.header("ratelimit-reset").to_i).to be_positive
          expect(second.status).to eq(200)
          expect(second.header("ratelimit-remaining")).to eq("0")
          expect(third.status).to eq(429)
          expect(third.json.dig("error", "code")).to eq("rate_limited")
          expect(third.json.dig("error", "message")).to include("Rate limit")
          expect(third.header("retry-after").to_i).to be_positive
          expect(third.header("ratelimit-remaining")).to eq("0")
          expect(third.header("ratelimit-limit")).to eq("2")
          expect(beta.status).to eq(200)
          expect(beta.header("x-expressir-tenant")).to eq("beta")
          expect([health_one.status, health_two.status]).to all(eq(200))
          expect(health_three.status).to eq(429)
        end
      end
    end
  end

  it "matches local file receipts for valid and invalid schemas" do
    Dir.mktmpdir do |dir|
      valid_expected = Dir.chdir(dir) do
        File.binwrite("demo.exp", valid_schema)
        Expressir::ValidationReceipt.generate(["demo.exp"], timestamp: false)
      end
      invalid_expected = Dir.chdir(dir) do
        File.binwrite("broken.exp", invalid_schema)
        Expressir::ValidationReceipt.generate(["broken.exp"], timestamp: false)
      end
      server = hosted_server(dir)
      with_bound_server(server) do |port|
        valid_payload = {
          "sources" => [{ "path" => "demo.exp", "source" => valid_schema }],
        }
        invalid_payload = {
          "sources" => [{ "path" => "broken.exp",
                          "source" => invalid_schema }],
        }
        first = http_post(port, "/v1/receipt", valid_payload,
                          headers: alpha_headers)
        second = http_post(port, "/v1/receipt", valid_payload,
                           headers: alpha_headers)
        invalid = http_post(port, "/v1/receipt", invalid_payload,
                            headers: alpha_headers)
        verify_dir = File.join(dir, "verify")
        Dir.mkdir(verify_dir)
        File.binwrite(File.join(verify_dir, "demo.exp"), valid_schema)
        File.binwrite(File.join(verify_dir, "receipt.json"), first.body)
        File.binwrite(File.join(verify_dir, "broken.exp"), invalid_schema)
        File.binwrite(File.join(verify_dir, "broken-receipt.json"),
                      invalid.body)
        verified_valid = Expressir::ValidationReceipt.verify_file(
          File.join(verify_dir, "receipt.json"),
        )
        verified_invalid = Expressir::ValidationReceipt.verify_file(
          File.join(verify_dir, "broken-receipt.json"),
        )
        aggregate_failures do
          expect(first.status).to eq(200)
          expect(first.body).to eq(valid_expected)
          expect(second.body).to eq(first.body)
          expect(invalid.status).to eq(200)
          expect(invalid.body).to eq(invalid_expected)
          expect(invalid.json.dig("summary", "ok")).to be(false)
          expect(verified_valid["verified"]).to be(true)
          expect(verified_invalid["verified"]).to be(true)
        end
      end
    end
  end

  it "matches local check and SARIF reports for valid and invalid schemas" do
    Dir.mktmpdir do |dir|
      local_app = Expressir::HttpApi::App.new
      sarif_valid = local_sarif(dir, "demo.exp", valid_schema)
      sarif_invalid = local_sarif(dir, "broken.exp", invalid_schema)
      server = hosted_server(dir)
      with_bound_server(server) do |port|
        check_valid = { "source" => valid_schema }
        check_invalid = { "source" => invalid_schema }
        sarif_valid_req = {
          "source" => valid_schema, "format" => "sarif",
          "artifact_path" => "demo.exp"
        }
        sarif_invalid_req = {
          "source" => invalid_schema, "format" => "sarif",
          "artifact_path" => "broken.exp"
        }
        valid = http_post(port, "/v1/check", check_valid,
                          headers: alpha_headers)
        invalid = http_post(port, "/v1/check", check_invalid,
                            headers: alpha_headers)
        sarif_valid_http = http_post(port, "/v1/check", sarif_valid_req,
                                     headers: alpha_headers)
        sarif_invalid_http = http_post(port, "/v1/check", sarif_invalid_req,
                                       headers: alpha_headers)
        sarif_invalid_again = http_post(port, "/v1/check", sarif_invalid_req,
                                        headers: alpha_headers)
        aggregate_failures do
          expect(valid.status).to eq(200)
          expect(valid.body)
            .to eq(local_post(local_app, "/v1/check", check_valid).body)
          expect(invalid.body)
            .to eq(local_post(local_app, "/v1/check", check_invalid).body)
          expect(invalid.json["valid"]).to be(false)
          expect(sarif_valid_http.status).to eq(200)
          expect(sarif_valid_http.header("content-type"))
            .to eq("application/sarif+json; charset=utf-8")
          expect(sarif_valid_http.json).to eq(sarif_valid)
          expect(sarif_invalid_http.json).to eq(sarif_invalid)
          expect(sarif_invalid_again.body).to eq(sarif_invalid_http.body)
        end
      end
    end
  end

  it "matches the local engine for valid and invalid populations" do
    Dir.mktmpdir do |dir|
      registry = Expressir::Mcp::ToolRegistry.new
      cases = [
        ["validate_population", "exchange", invalid_exchange_population],
        ["validate_population_semantic", "semantic", invalid_semantic_population],
        ["type_population", "typing", invalid_typing_population],
      ]
      server = hosted_server(dir)
      with_bound_server(server) do |port|
        cases.each do |tool, mode, invalid_pop|
          valid_payload = {
            "mode" => mode, "schema_source" => population_schema,
            "population_source" => valid_population
          }
          invalid_payload = valid_payload.merge(
            "population_source" => invalid_pop,
          )
          valid = http_post(port, "/v1/validate", valid_payload,
                            headers: alpha_headers)
          valid_again = http_post(port, "/v1/validate", valid_payload,
                                  headers: alpha_headers)
          invalid = http_post(port, "/v1/validate", invalid_payload,
                              headers: alpha_headers)
          expected_valid = registry.tool(tool).call(
            "schema_source" => population_schema,
            "population_source" => valid_population,
          )
          expected_invalid = registry.tool(tool).call(
            "schema_source" => population_schema,
            "population_source" => invalid_pop,
          )
          aggregate_failures "mode #{mode}" do
            expect(valid.status).to eq(200)
            expect(valid.body).to eq(valid_again.body)
            expect(valid.json["valid"]).to be(true)
            expect(valid.json).to eq(expected_valid)
            expect(invalid.json["valid"]).to be(false)
            expect(invalid.json).to eq(expected_invalid)
          end
        end
        semantic = http_post(port, "/v1/validate", {
                               "mode" => "semantic",
                               "schema_source" => population_schema,
                               "population_source" => invalid_semantic_population,
                             }, headers: alpha_headers)
        expect(semantic.json.dig("findings", 0, "rule_id")).to eq("WR1")
      end
    end
  end

  it "lets explicit CLI flags override the config file and EXPRESSIR_SERVE_CONFIG" do
    Dir.mktmpdir do |dir|
      ENV["EXPRESSIR_TOKEN_ALPHA"] = "alpha-secret"
      path = write_hosted_config(dir, port: 9999, max_body: 1024)
      overridden = Expressir::Commands::Serve.new({
                                                    "config" => path,
                                                    "port" => 0,
                                                    "max_body" => 2048,
                                                  }).build_server
      ENV["EXPRESSIR_SERVE_CONFIG"] = path
      from_env = Expressir::Commands::Serve.new({}).build_server
      ENV.delete("EXPRESSIR_SERVE_CONFIG")
      ENV["EXPRESSIR_TEST_TOKEN"] = "cli-secret"
      cli_token = Expressir::Commands::Serve.new({
                                                   "config" => path,
                                                   "port" => 0,
                                                   "token_env" => "EXPRESSIR_TEST_TOKEN",
                                                 }).build_server
      aggregate_failures do
        expect(overridden.host).to eq("127.0.0.1")
        expect(overridden.port).to eq(0)
        expect(overridden.max_body).to eq(2048)
        expect(from_env.port).to eq(9999)
        expect(from_env.max_body).to eq(1024)
        expect do
          Expressir::Commands::Serve.new({
                                           "config" => File.join(dir, "nope.yml"),
                                         }).build_server
        end.to raise_error(Thor::Error, /config file not found/)
      end
      with_bound_server(cli_token) do |port|
        rejected = http_get(port, "/openapi.json", headers: alpha_headers)
        accepted = http_get(port, "/openapi.json", headers: {
                              "Authorization" => "Bearer cli-secret",
                            })
        aggregate_failures do
          expect(rejected.status).to eq(401)
          expect(accepted.status).to eq(200)
          expect(accepted.header("x-expressir-tenant")).to be_nil
        end
      end
    end
  end
end
