# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "json"
require "socket"

RSpec.describe Expressir::Mcp::HttpTransport do
  include Expressir::HttpSpecHelper

  let(:accept_headers) do
    {
      "Accept" => "application/json, text/event-stream",
      "Content-Type" => "application/json",
    }
  end

  let(:schema) do
    <<~EXPRESS
      SCHEMA mcp_http_demo;
        ENTITY e;
          x : INTEGER;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end

  let(:started) { start_http_server(handler: described_class.new) }
  let(:port) { started.server.port }

  after do
    stop_http_server(started)
  end

  def mcp_post(body, headers = {})
    http_post(port, "/mcp", body, headers: accept_headers.merge(headers))
  end

  def initialize_session(protocol_version: "2025-06-18")
    result = mcp_post(
      "jsonrpc" => "2.0", "id" => 1, "method" => "initialize",
      "params" => {
        "protocolVersion" => protocol_version,
        "capabilities" => {},
        "clientInfo" => { "name" => "spec", "version" => "1" },
      }
    )
    [result, result.header("mcp-session-id")]
  end

  def rpc(method, id: 10, params: nil)
    message = { "jsonrpc" => "2.0", "id" => id, "method" => method }
    message["params"] = params unless params.nil?
    message
  end

  it "answers initialize, returns Mcp-Session-Id and negotiates protocol versions" do
    result, session_id = initialize_session
    body = result.json
    aggregate_failures do
      expect(result.status).to eq(200)
      expect(result.header("content-type")).to eq("application/json; charset=utf-8")
      expect(session_id).to match(/\A[0-9a-f]{32}\z/)
      expect(body["jsonrpc"]).to eq("2.0")
      expect(body["id"]).to eq(1)
      expect(body.dig("result", "protocolVersion")).to eq("2025-06-18")
      expect(body.dig("result", "capabilities"))
        .to eq("tools" => { "listChanged" => false })
      expect(body.dig("result", "serverInfo")).to eq(
        "name" => "expressir", "version" => Expressir::Version::VERSION,
      )
      expect(body.dig("result", "instructions")).to include("EXPRESS")
    end

    latest, = initialize_session(protocol_version: "2025-11-25")
    old, = initialize_session(protocol_version: "2024-11-05")
    unknown, = initialize_session(protocol_version: "2099-01-01")
    aggregate_failures do
      expect(latest.json.dig("result", "protocolVersion")).to eq("2025-11-25")
      expect(old.json.dig("result", "protocolVersion")).to eq("2025-03-26")
      expect(unknown.json.dig("result", "protocolVersion")).to eq("2025-03-26")
    end
  end

  it "accepts notifications with 202 and answers tools/list and tools/call" do
    _, session_id = initialize_session
    headers = { "Mcp-Session-Id" => session_id,
                "MCP-Protocol-Version" => "2025-06-18" }
    notification = mcp_post(
      { "jsonrpc" => "2.0", "method" => "notifications/initialized" }, headers
    )
    listing = mcp_post(rpc("tools/list", id: 2), headers)
    call = mcp_post(
      rpc("tools/call", id: 3, params: {
            "name" => "parse_schema",
            "arguments" => { "source" => schema },
          }), headers
    )
    broken = mcp_post(
      rpc("tools/call", id: 4, params: {
            "name" => "parse_schema",
            "arguments" => { "source" => "$$$ not express" },
          }), headers
    )
    unknown_tool = mcp_post(
      rpc("tools/call", id: 5, params: { "name" => "no_such_tool" }), headers
    )
    aggregate_failures do
      expect(notification.status).to eq(202)
      expect(notification.body).to eq("")
      expect(listing.status).to eq(200)
      names = listing.json.dig("result", "tools").map { |tool| tool["name"] }
      expect(names).to include(
        "parse_schema", "check", "format", "validate_population",
        "validate_population_semantic", "type_population", "compare", "interop",
        "evaluate", "p28", "schema_inventory"
      )
      expect(names.size).to be >= 21
      expect(call.status).to eq(200)
      payload = JSON.parse(call.json.dig("result", "content", 0, "text"))
      expect(payload["format"]).to eq("inventory")
      expect(payload.dig("schemas", 0, "id")).to eq("mcp_http_demo")
      expect(broken.status).to eq(200)
      expect(broken.json.dig("result", "isError")).to be(true)
      expect(unknown_tool.status).to eq(200)
      expect(unknown_tool.json.dig("error", "code")).to eq(-32602)
      expect(unknown_tool.json.dig("error", "message")).to include("Unknown tool")
    end
  end

  it "requires a session for non-initialize requests and reports unknown sessions" do
    missing = mcp_post(rpc("ping", id: 1))
    unknown = mcp_post(rpc("ping", id: 2), { "Mcp-Session-Id" => "deadbeef" })
    _, session_id = initialize_session
    mismatched = mcp_post(rpc("ping", id: 3), {
                            "Mcp-Session-Id" => session_id,
                            "MCP-Protocol-Version" => "2025-11-25",
                          })
    unsupported = mcp_post(rpc("ping", id: 4), {
                             "Mcp-Session-Id" => session_id,
                             "MCP-Protocol-Version" => "1999-01-01",
                           })
    aggregate_failures do
      expect(missing.status).to eq(400)
      expect(missing.json.dig("error", "code")).to eq(-32600)
      expect(unknown.status).to eq(404)
      expect(unknown.json.dig("error", "code")).to eq(-32001)
      expect(mismatched.status).to eq(400)
      expect(mismatched.json.dig("error", "message"))
        .to include("does not match")
      expect(unsupported.status).to eq(400)
      expect(unsupported.json.dig("error", "message"))
        .to include("Unsupported MCP-Protocol-Version")
    end
  end

  it "returns JSON-RPC errors for malformed JSON and bad requests" do
    malformed = mcp_post("{not json")
    not_object = mcp_post("[1]")
    _, session_id = initialize_session
    bad_envelope = mcp_post({ "jsonrpc" => "2.0", "id" => 1 },
                            { "Mcp-Session-Id" => session_id })
    wrong_type = mcp_post(
      JSON.generate("jsonrpc" => "2.0", "id" => 1, "method" => "ping"),
      { "Content-Type" => "text/plain" },
    )
    aggregate_failures do
      expect(malformed.status).to eq(400)
      expect(malformed.json.dig("error", "code")).to eq(-32700)
      expect(not_object.status).to eq(400)
      expect(not_object.json.dig("error", "code")).to eq(-32600)
      expect(wrong_type.status).to eq(415)
      expect(wrong_type.json.dig("error", "code")).to eq(-32600)
      expect(bad_envelope.status).to eq(200)
      expect(bad_envelope.json.dig("error", "code")).to eq(-32600)
      expect(bad_envelope.json["id"]).to eq(1)
    end
  end

  it "handles JSON-RPC batches and notification-only batches" do
    _, session_id = initialize_session
    headers = { "Mcp-Session-Id" => session_id }
    batch = mcp_post([
                       rpc("ping", id: 1),
                       rpc("ping", id: 2),
                       { "jsonrpc" => "2.0", "method" => "notifications/initialized" },
                     ], headers)
    notifications_only = mcp_post([
                                    { "jsonrpc" => "2.0", "method" => "notifications/initialized" },
                                  ], headers)
    aggregate_failures do
      expect(batch.status).to eq(200)
      responses = batch.json
      expect(responses).to be_an(Array)
      expect(responses.map { |item| item["id"] }).to eq([1, 2])
      expect(notifications_only.status).to eq(202)
      expect(notifications_only.body).to eq("")
    end
  end

  it "terminates a session with DELETE and refuses the stale session id" do
    _, session_id = initialize_session
    headers = { "Mcp-Session-Id" => session_id }
    deleted = http_delete(port, "/mcp", headers: headers)
    after = mcp_post(rpc("ping", id: 2), headers)
    again = http_delete(port, "/mcp", headers: headers)
    no_header = http_delete(port, "/mcp")
    aggregate_failures do
      expect(deleted.status).to eq(204)
      expect(deleted.body).to eq("")
      expect(after.status).to eq(404)
      expect(after.json.dig("error", "code")).to eq(-32001)
      expect(again.status).to eq(404)
      expect(no_header.status).to eq(400)
    end
  end

  it "opens an SSE stream on GET and keeps serving after the client closes it" do
    _, session_id = initialize_session
    socket = TCPSocket.new("127.0.0.1", port)
    begin
      socket.write(
        "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\n" \
        "Accept: text/event-stream\r\nMcp-Session-Id: #{session_id}\r\n\r\n",
      )
      ready = socket.wait_readable(3)
      # The server writes the response headers and the first SSE comment in
      # separate writes, so a single read_nonblock may see only the headers.
      chunk = +""
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        piece = socket.read_nonblock(4096, exception: false)
        if piece == :wait_readable
          socket.wait_readable(0.2)
          next
        end
        break if piece.nil?

        chunk << piece
        break if chunk.include?(": expressir mcp stream #{session_id}")
      end
    ensure
      socket.close
    end
    head = parse_raw_response(chunk.to_s)
    ping = mcp_post(rpc("ping", id: 9), { "Mcp-Session-Id" => session_id })
    not_acceptable = http_get(port, "/mcp", headers: {
                                "Accept" => "application/json",
                                "Mcp-Session-Id" => session_id,
                              })
    unknown = http_get(port, "/mcp", headers: {
                         "Accept" => "text/event-stream",
                         "Mcp-Session-Id" => "nope",
                       })
    aggregate_failures do
      expect(ready).not_to be_nil
      expect(head[:status]).to eq(200)
      expect(head[:headers]["content-type"]).to start_with("text/event-stream")
      expect(head[:headers]["cache-control"]).to eq("no-cache")
      expect(head[:headers]["mcp-session-id"]).to eq(session_id)
      expect(head[:body]).to include(": expressir mcp stream #{session_id}")
      expect(ping.status).to eq(200)
      expect(ping.json["result"]).to eq({})
      expect(not_acceptable.status).to eq(406)
      expect(unknown.status).to eq(404)
    end
  end

  it "rejects paths other than /mcp and non-POST session creations" do
    wrong_path = http_post(port, "/other", rpc("ping", id: 1),
                           headers: accept_headers)
    wrong_method = http_request(port, "GET", "/mcp", headers: {
                                  "Accept" => "text/event-stream",
                                })
    aggregate_failures do
      expect(wrong_path.status).to eq(404)
      expect(wrong_path.json.dig("error", "code")).to eq(-32600)
      expect(wrong_method.status).to eq(400)
      expect(wrong_method.json.dig("error", "message")).to include("Mcp-Session-Id")
    end
  end

  it "shares the server Origin check" do
    result = mcp_post(
      rpc("ping", id: 1), { "Origin" => "https://evil.example" }
    )
    aggregate_failures do
      expect(result.status).to eq(403)
      expect(result.json.dig("error", "code")).to eq("forbidden_origin")
    end
  end
end
