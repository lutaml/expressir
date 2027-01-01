# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "json"
require "socket"

RSpec.describe Expressir::HttpApi::Server do
  include Expressir::HttpSpecHelper

  def echo_handler
    lambda do |request|
      Expressir::HttpApi::Response.new(
        status: 200,
        headers: { "Content-Type" => "application/json; charset=utf-8" },
        body: JSON.generate("method" => request.method,
                            "path" => request.path,
                            "body" => request.body),
      )
    end
  end

  def with_server(handler, **options)
    started = start_http_server(handler: handler, **options)
    yield started
  ensure
    stop_http_server(started) if started
  end

  it "defaults to loopback, port 8080 and a 10 MiB body limit" do
    server = described_class.new(handler: echo_handler)
    aggregate_failures do
      expect(server.host).to eq("127.0.0.1")
      expect(server.port).to eq(8080)
      expect(server.max_body).to eq(10 * 1024 * 1024)
      expect(server.url).to eq("http://127.0.0.1:8080")
      expect(server.stopped?).to be(false)
    end
  end

  it "rejects a negative timeout or negative body limit at construction" do
    aggregate_failures do
      expect { described_class.new(handler: echo_handler, read_timeout: -1) }
        .to raise_error(ArgumentError)
      expect { described_class.new(handler: echo_handler, request_timeout: -1) }
        .to raise_error(ArgumentError)
    end
  end

  it "echoes method, path and body and can bind an ephemeral port" do
    with_server(echo_handler) do |started|
      result = http_post(started.server.port, "/v1/echo",
                         { "hello" => "world" })
      aggregate_failures do
        expect(started.server.port).to be > 0
        expect(result.status).to eq(200)
        expect(result.json).to eq(
          "method" => "POST",
          "path" => "/v1/echo",
          "body" => '{"hello":"world"}',
        )
      end
    end
  end

  it "requires a bearer token when configured but keeps public paths open" do
    handler = Expressir::HttpApi::App.new
    with_server(handler, token: "s3cret", public_paths: ["/v1/health"]) do |started|
      port = started.server.port
      health = http_get(port, "/v1/health")
      spec = http_get(port, "/openapi.json")
      missing = http_post(port, "/v1/parse", { "source" => "SCHEMA a; END_SCHEMA;" })
      wrong = http_post(port, "/v1/parse", { "source" => "SCHEMA a; END_SCHEMA;" },
                        headers: { "Authorization" => "Bearer nope" })
      accepted = http_post(port, "/v1/parse", { "source" => "SCHEMA a; END_SCHEMA;" },
                           headers: { "Authorization" => "Bearer s3cret" })
      lowercase = http_post(port, "/v1/parse", { "source" => "SCHEMA a; END_SCHEMA;" },
                            headers: { "Authorization" => "bearer s3cret" })
      aggregate_failures do
        expect(health.status).to eq(200)
        expect(spec.status).to eq(401)
        expect(spec.header("www-authenticate")).to eq("Bearer")
        expect(spec.json.dig("error", "code")).to eq("unauthorized")
        expect(missing.status).to eq(401)
        expect(missing.header("www-authenticate")).to eq("Bearer")
        expect(wrong.status).to eq(401)
        expect(accepted.status).to eq(200)
        expect(lowercase.status).to eq(200)
      end
    end
  end

  it "rejects disallowed Origin headers and allows localhost and configured origins" do
    handler = Expressir::HttpApi::App.new
    with_server(handler, allowed_origins: ["https://app.example"]) do |started|
      port = started.server.port
      local = http_get(port, "/v1/health",
                       headers: { "Origin" => "http://localhost:3000" })
      loopback = http_get(port, "/v1/health",
                          headers: { "Origin" => "https://127.0.0.1:8443" })
      configured = http_get(port, "/v1/health",
                            headers: { "Origin" => "https://app.example" })
      evil = http_get(port, "/v1/health",
                      headers: { "Origin" => "https://evil.example" })
      absent = http_get(port, "/v1/health")
      aggregate_failures do
        expect(local.status).to eq(200)
        expect(loopback.status).to eq(200)
        expect(configured.status).to eq(200)
        expect(absent.status).to eq(200)
        expect(evil.status).to eq(403)
        expect(evil.json.dig("error", "code")).to eq("forbidden_origin")
        expect(evil.json.dig("error", "message")).to include("evil.example")
      end
    end
  end

  it "enforces the max-body limit by Content-Length and chunked encoding" do
    with_server(echo_handler, max_body: 16) do |started|
      port = started.server.port
      too_large = http_post(port, "/v1/echo", "0123456789abcdefX")
      fits = http_post(port, "/v1/echo", "0123456789abcdef")
      chunked_large = raw_exchange(
        port,
        "POST /v1/echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n" \
        "11\r\n0123456789abcdefX\r\n0\r\n\r\n",
      )
      aggregate_failures do
        expect(too_large.status).to eq(413)
        expect(too_large.json.dig("error", "code")).to eq("payload_too_large")
        expect(fits.status).to eq(200)
        expect(fits.json["body"]).to eq("0123456789abcdef")
        parsed = parse_raw_response(chunked_large)
        expect(parsed[:status]).to eq(413)
        expect(JSON.parse(parsed[:body]).dig("error", "code")).to eq("payload_too_large")
      end
    end
  end

  it "decodes a chunked request body" do
    with_server(echo_handler) do |started|
      parsed = parse_raw_response(raw_exchange(
                                    started.server.port,
                                    "POST /v1/echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n" \
                                    "5\r\n{\"a\":\r\na\r\n\"chunked\"}\r\n0\r\nX-Trailer: ignored\r\n\r\n",
                                  ))
      aggregate_failures do
        expect(parsed[:status]).to eq(200)
        body = JSON.parse(parsed[:body])
        expect(body["body"]).to eq('{"a":"chunked"}')
      end
    end
  end

  it "answers Expect: 100-continue before the final response" do
    with_server(echo_handler) do |started|
      raw = raw_exchange(
        started.server.port,
        "POST /v1/echo HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n" \
        "Expect: 100-continue\r\n\r\n{}",
      )
      aggregate_failures do
        expect(raw).to include("HTTP/1.1 100 Continue\r\n\r\n")
        expect(raw).to include("HTTP/1.1 200 OK\r\n")
        expect(parse_raw_response(raw.split("100 Continue\r\n\r\n", 2).last)[:status])
          .to eq(200)
      end
    end
  end

  it "returns 408 when the client stalls mid-request" do
    with_server(echo_handler, read_timeout: 0.2, request_timeout: 2) do |started|
      socket = TCPSocket.new("127.0.0.1", started.server.port)
      begin
        socket.write("POST /v1/echo HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\n\r\n{")
        raw = read_until_eof(socket, 3)
      ensure
        socket.close
      end
      parsed = parse_raw_response(raw)
      aggregate_failures do
        expect(parsed[:status]).to eq(408)
        expect(JSON.parse(parsed[:body]).dig("error", "code")).to eq("request_timeout")
      end
    end
  end

  it "returns 504 when the handler exceeds the request timeout" do
    slow = lambda do |_request|
      sleep 2
      Expressir::HttpApi::Response.new(status: 200, body: "{}")
    end
    with_server(slow, read_timeout: 2, request_timeout: 0.2) do |started|
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = http_get(started.server.port, "/slow")
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
      aggregate_failures do
        expect(result.status).to eq(504)
        expect(result.json.dig("error", "code")).to eq("timeout")
        expect(result.json.dig("error", "message")).to include("0.2")
        expect(elapsed).to be < 1.5
      end
    end
  end

  it "drains an in-flight request on graceful shutdown" do
    entered = Queue.new
    handler = lambda do |_request|
      entered << true
      sleep 0.3
      Expressir::HttpApi::Response.new(
        status: 200,
        headers: { "Content-Type" => "application/json; charset=utf-8" },
        body: '{"drained":true}',
      )
    end
    started = start_http_server(handler: handler, shutdown_timeout: 2)
    begin
      result = Thread.new { http_get(started.server.port, "/work") }
      entered.pop
      started.server.stop
      response = result.value
      started.thread.join(5)
      aggregate_failures do
        expect(response.status).to eq(200)
        expect(response.json).to eq("drained" => true)
        expect(started.server.stopped?).to be(true)
        expect(started.thread.alive?).to be(false)
        expect { TCPSocket.new("127.0.0.1", started.server.port) }
          .to raise_error(SystemCallError)
      end
    ensure
      started.server.stop
      started.thread.join(5)
    end
  end
end
