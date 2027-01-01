# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "json"
require "stringio"

RSpec.describe Expressir::Mcp::Server do
  def run_session(messages)
    lines = messages.map do |message|
      message.is_a?(String) ? message : JSON.generate(message)
    end
    input = StringIO.new("#{lines.join("\n")}\n")
    output = StringIO.new
    status = described_class.new(
      input: input, output: output, version: "9.9.9",
    ).run
    [status, output.string]
  end

  def responses(output)
    output.lines.map { |line| JSON.parse(line) }
  end

  def request(id, method, params = nil)
    message = { "jsonrpc" => "2.0", "id" => id, "method" => method }
    message["params"] = params unless params.nil?
    message
  end

  def tool_call(id, name, arguments = {})
    request(id, "tools/call", { "name" => name, "arguments" => arguments })
  end

  let(:initialize_params) do
    {
      "protocolVersion" => "2025-03-26",
      "capabilities" => {},
      "clientInfo" => { "name" => "spec", "version" => "1" },
    }
  end

  let(:schema) do
    <<~EXPRESS
      SCHEMA frame_demo;
        ENTITY e;
          x : INTEGER;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end

  it "answers initialize, ignores notifications and answers ping" do
    status, output = run_session([
                                   request(1, "initialize", initialize_params),
                                   { "jsonrpc" => "2.0", "method" => "notifications/initialized" },
                                   request(2, "ping"),
                                 ])
    messages = responses(output)
    init = messages[0]["result"]
    aggregate_failures do
      expect(status).to eq(0)
      expect(messages.size).to eq(2)
      expect(messages[0]["id"]).to eq(1)
      expect(init["protocolVersion"]).to eq("2025-03-26")
      expect(init["capabilities"]).to eq("tools" => { "listChanged" => false })
      expect(init["serverInfo"]).to eq("name" => "expressir", "version" => "9.9.9")
      expect(init["instructions"]).to include("EXPRESS")
      expect(messages[1]["id"]).to eq(2)
      expect(messages[1]["result"]).to eq({})
    end
  end

  it "echoes supported protocol versions and falls back for unknown ones" do
    _, supported_output = run_session([
                                        request(1, "initialize", { "protocolVersion" => "2024-11-05" }),
                                      ])
    _, unknown_output = run_session([
                                      request(2, "initialize", { "protocolVersion" => "2099-01-01" }),
                                    ])
    aggregate_failures do
      expect(responses(supported_output).first.dig("result", "protocolVersion"))
        .to eq("2024-11-05")
      expect(responses(unknown_output).first.dig("result", "protocolVersion"))
        .to eq("2025-03-26")
    end
  end

  it "lists every tool with a description and JSON Schema" do
    _, output = run_session([request(1, "tools/list")])
    tools = responses(output).first.dig("result", "tools")
    names = tools.map { |tool| tool["name"] }
    aggregate_failures do
      expect(names).to include(
        "parse_schema", "check", "format", "validate_population",
        "validate_population_semantic", "type_population", "xref", "compare",
        "patch", "interop", "evaluate", "p28", "remarks", "session",
        "schema_inventory", "coverage", "concat_schema", "flatten_schema",
        "slice_schema", "migrate", "lsp_symbols", "lsp_inventory",
        "lsp_rename_edits"
      )
      expect(names.uniq.size).to eq(names.size)
      tools.each do |tool|
        expect(tool["description"]).to be_a(String)
        expect(tool["inputSchema"]).to be_a(Hash)
      end
    end
  end

  it "calls tools over newline-delimited framing" do
    _, output = run_session([
                              tool_call(1, "parse_schema", { "source" => schema }),
                              tool_call(2, "schema_inventory", { "source" => schema }),
                            ])
    messages = responses(output)
    first = JSON.parse(messages[0].dig("result", "content", 0, "text"))
    second = JSON.parse(messages[1].dig("result", "content", 0, "text"))
    aggregate_failures do
      expect(messages.size).to eq(2)
      expect(messages[0]["result"]).not_to have_key("isError")
      expect(first["format"]).to eq("inventory")
      expect(first.dig("schemas", 0, "id")).to eq("frame_demo")
      expect(second.dig("schemas", 0, "id")).to eq("frame_demo")
    end
  end

  it "recovers from a malformed JSON line" do
    _, output = run_session(["{not json", request(1, "ping")])
    messages = responses(output)
    aggregate_failures do
      expect(messages[0]["id"]).to be_nil
      expect(messages[0]["error"]["code"]).to eq(-32700)
      expect(messages[1]["id"]).to eq(1)
      expect(messages[1]["result"]).to eq({})
    end
  end

  it "returns JSON-RPC errors for unknown methods, unknown tools and invalid requests" do
    _, output = run_session([
                              request(1, "resources/subscribe", {}),
                              tool_call(2, "no_such_tool"),
                              { "id" => 3, "method" => "ping" },
                              tool_call(4, "parse_schema", "not-an-object"),
                              request(5, "tools/call", {}),
                            ])
    messages = responses(output)
    aggregate_failures do
      expect(messages[0]["id"]).to eq(1)
      expect(messages[0]["error"]["code"]).to eq(-32601)
      expect(messages[1]["id"]).to eq(2)
      expect(messages[1]["error"]["code"]).to eq(-32602)
      expect(messages[1]["error"]["message"]).to include("Unknown tool")
      expect(messages[2]["id"]).to eq(3)
      expect(messages[2]["error"]["code"]).to eq(-32600)
      expect(messages[3]["id"]).to eq(4)
      expect(messages[3]["error"]["code"]).to eq(-32602)
      expect(messages[4]["id"]).to eq(5)
      expect(messages[4]["error"]["code"]).to eq(-32602)
    end
  end

  it "reports tool execution failures as isError results" do
    _, output = run_session([
                              tool_call(1, "parse_schema", { "source" => "SCHEMA broken;\nENTITY e\n ???\n" }),
                              request(2, "ping"),
                            ])
    messages = responses(output)
    result = messages[0]["result"]
    aggregate_failures do
      expect(result["isError"]).to be(true)
      expect(result.dig("content", 0, "type")).to eq("text")
      expect(result.dig("content", 0, "text")).not_to be_empty
      expect(messages[1]["result"]).to eq({})
    end
  end
end
