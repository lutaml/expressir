# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "json"

RSpec.describe "HTTP CLI commands" do # rubocop:disable RSpec/DescribeClass
  include Expressir::ConsoleHelper
  include Expressir::HttpSpecHelper

  around do |example|
    keys = %w[EXPRESSIR_HTTP_TOKEN EXPRESSIR_HTTP_ALLOW_ORIGIN
              EXPRESSIR_TEST_TOKEN EXPRESSIR_TEST_MISSING]
    saved = keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    keys.each { |key| ENV.delete(key) }
    example.run
  ensure
    keys.each do |key|
      saved[key].nil? ? ENV.delete(key) : ENV[key] = saved[key]
    end
  end

  def with_bound_server(server)
    server.bind
    thread = Thread.new { server.serve }
    yield server.port
  ensure
    server.stop
    thread&.join(5)
  end

  it "lists serve and mcp in the CLI help" do
    out = capture_stdout { Expressir::Cli.start(["help"]) }
    serve_line = out.lines.find { |line| line.match?(/\bserve\b/) }
    mcp_line = out.lines.find { |line| line.match?(/\bmcp\b/) }
    aggregate_failures do
      expect(serve_line).not_to be_nil
      expect(serve_line).to include("HTTP JSON API")
      expect(mcp_line).not_to be_nil
      expect(mcp_line).to include("Model")
    end
  end

  it "documents serve options" do
    out = capture_stdout { Expressir::Cli.start(["help", "serve"]) }
    aggregate_failures do
      %w[--host --port --max-body --timeout --token-env --allow-origin --config]
        .each { |flag| expect(out).to include(flag) }
      expect(out).to include("127.0.0.1")
      expect(out).to include("8080")
      expect(out).to include("10485760")
      expect(out).to include("EXPRESSIR_SERVE_CONFIG")
    end
  end

  it "documents mcp --http options" do
    out = capture_stdout { Expressir::Cli.start(["help", "mcp"]) }
    aggregate_failures do
      expect(out).to include("--http")
      expect(out).to include("--port")
      expect(out).to include("--host")
      expect(out).to include("8081")
    end
  end

  it "builds a serve server with the documented defaults" do
    server = Expressir::Commands::Serve.new({}).build_server
    aggregate_failures do
      expect(server.host).to eq("127.0.0.1")
      expect(server.port).to eq(8080)
      expect(server.max_body).to eq(10 * 1024 * 1024)
    end
  end

  it "builds the mcp --http server on port 8081 by default" do
    server = Expressir::Commands::Mcp.new({ "http" => true }).build_http_server
    aggregate_failures do
      expect(server.host).to eq("127.0.0.1")
      expect(server.port).to eq(8081)
    end
  end

  it "serves the HTTP API from the serve command over a real socket" do
    command = Expressir::Commands::Serve.new({ "host" => "127.0.0.1", "port" => 0 })
    with_bound_server(command.build_server) do |port|
      health = http_get(port, "/v1/health")
      api = http_post(port, "/v1/parse", {
                        "source" => "SCHEMA cli_demo; ENTITY e; x : INTEGER; END_ENTITY; END_SCHEMA;",
                      })
      aggregate_failures do
        expect(health.status).to eq(200)
        expect(health.json["service"]).to eq("expressir")
        expect(api.status).to eq(200)
        expect(api.json.dig("schemas", 0, "id")).to eq("cli_demo")
      end
    end
  end

  it "serves MCP over Streamable HTTP from the mcp --http command" do
    command = Expressir::Commands::Mcp.new({
                                             "http" => true, "host" => "127.0.0.1",
                                             "port" => 0
                                           })
    with_bound_server(command.build_http_server) do |port|
      result = http_post(
        port, "/mcp",
        { "jsonrpc" => "2.0", "id" => 1, "method" => "initialize",
          "params" => { "protocolVersion" => "2025-11-25" } },
        headers: { "Accept" => "application/json, text/event-stream" }
      )
      aggregate_failures do
        expect(result.status).to eq(200)
        expect(result.header("mcp-session-id")).to match(/\A[0-9a-f]{32}\z/)
        expect(result.json.dig("result", "protocolVersion")).to eq("2025-11-25")
      end
    end
  end

  it "rejects invalid HTTP options with Thor::Error" do
    aggregate_failures do
      expect { Expressir::Commands::Serve.new({ "port" => 70_000 }).build_server }
        .to raise_error(Thor::Error, /between 0 and 65535/)
      expect { Expressir::Commands::Serve.new({ "port" => "abc" }).build_server }
        .to raise_error(Thor::Error, /must be an integer/)
      expect { Expressir::Commands::Serve.new({ "max_body" => 0 }).build_server }
        .to raise_error(Thor::Error, /must be positive/)
      expect { Expressir::Commands::Serve.new({ "timeout" => -1 }).build_server }
        .to raise_error(Thor::Error, /zero or positive/)
      expect do
        Expressir::Commands::Serve.new({ "token_env" => "EXPRESSIR_TEST_MISSING" })
          .build_server
      end.to raise_error(Thor::Error, /EXPRESSIR_TEST_MISSING.*not set/)
    end
  end

  it "requires a bearer token from --token-env while keeping health public" do
    ENV["EXPRESSIR_TEST_TOKEN"] = "cli-secret"
    command = Expressir::Commands::Serve.new({
                                               "host" => "127.0.0.1", "port" => 0,
                                               "token_env" => "EXPRESSIR_TEST_TOKEN"
                                             })
    with_bound_server(command.build_server) do |port|
      health = http_get(port, "/v1/health")
      spec = http_get(port, "/openapi.json")
      authorized = http_get(port, "/openapi.json", headers: {
                              "Authorization" => "Bearer cli-secret",
                            })
      aggregate_failures do
        expect(health.status).to eq(200)
        expect(spec.status).to eq(401)
        expect(authorized.status).to eq(200)
      end
    end
  end

  it "honours EXPRESSIR_HTTP_TOKEN and --allow-origin" do
    ENV["EXPRESSIR_HTTP_TOKEN"] = "env-secret"
    command = Expressir::Commands::Serve.new({
                                               "host" => "127.0.0.1", "port" => 0,
                                               "allow_origin" => "https://app.example, https://other.example"
                                             })
    with_bound_server(command.build_server) do |port|
      no_token = http_get(port, "/openapi.json")
      allowed = http_get(port, "/openapi.json", headers: {
                           "Authorization" => "Bearer env-secret",
                           "Origin" => "https://other.example",
                         })
      rejected = http_get(port, "/openapi.json", headers: {
                            "Authorization" => "Bearer env-secret",
                            "Origin" => "https://evil.example",
                          })
      aggregate_failures do
        expect(no_token.status).to eq(401)
        expect(allowed.status).to eq(200)
        expect(rejected.status).to eq(403)
      end
    end
  end

  it "warns when binding a non-loopback host without a token" do
    loopback = capture_stderr do
      Expressir::Commands::Serve.new({ "host" => "127.0.0.1", "port" => 0 })
        .build_server
    end
    exposed = capture_stderr do
      Expressir::Commands::Serve.new({ "host" => "0.0.0.0", "port" => 0 })
        .build_server
    end
    ENV["EXPRESSIR_TEST_TOKEN"] = "tok"
    protected = capture_stderr do
      Expressir::Commands::Serve.new({
                                       "host" => "0.0.0.0", "port" => 0,
                                       "token_env" => "EXPRESSIR_TEST_TOKEN"
                                     }).build_server
    end
    aggregate_failures do
      expect(loopback).to eq("")
      expect(exposed).to include("warning", "non-loopback", "0.0.0.0")
      expect(protected).to eq("")
    end
  end
end
