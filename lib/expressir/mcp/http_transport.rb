# frozen_string_literal: true

require "json"
require "securerandom"

module Expressir
  module Mcp
    # MCP Streamable HTTP transport (MCP 2025-03-26 and later) on one
    # endpoint:
    #
    # * POST carries a JSON-RPC request, notification or batch. Requests
    #   answer `200` with an `application/json` JSON-RPC response;
    #   notifications (only) answer `202 Accepted` with no body.
    #   `initialize` opens a session and returns `Mcp-Session-Id`.
    # * GET opens the optional server-to-client SSE stream (keepalive
    #   comments) for a session.
    # * DELETE terminates a session.
    #
    # Sessions are isolated: each owns its own Dispatcher and
    # ToolRegistry, so stateful tools (the `session` editing tool) are
    # scoped to one MCP session. The transport plugs into
    # HttpApi::Server, which supplies body-size limits, read/execution
    # timeouts, Origin validation and optional bearer-token auth.
    class HttpTransport
      SESSION_HEADER = "Mcp-Session-Id"
      PROTOCOL_HEADER = "MCP-Protocol-Version"
      DEFAULT_MAX_SESSIONS = 128
      DEFAULT_SSE_KEEPALIVE = 15.0
      SESSION_NOT_FOUND = -32001
      STREAM_POLL_INTERVAL = 0.25
      ALLOWED_METHODS = "POST, GET, DELETE"
      ENDPOINT_PATH = "/mcp"

      Session = Struct.new(:id, :dispatcher, :protocol_version, :mutex,
                           :last_used, keyword_init: true)

      attr_reader :version

      def initialize(version: Expressir::Version::VERSION,
                     supported_versions: Protocol::STREAMABLE_HTTP_VERSIONS,
                     fallback_version: Protocol::LATEST_VERSION,
                     max_sessions: DEFAULT_MAX_SESSIONS,
                     sse_keepalive: DEFAULT_SSE_KEEPALIVE,
                     registry_factory: nil)
        @version = version
        @supported_versions = supported_versions
        @fallback_version = fallback_version
        @max_sessions = Integer(max_sessions)
        @sse_keepalive = Float(sse_keepalive)
        @registry_factory = registry_factory || -> { ToolRegistry.new }
        @sessions = {}
        @sessions_mutex = Mutex.new
      end

      # HttpApi::Server handler entry point.
      def call(request)
        unless request.path == ENDPOINT_PATH
          return rpc_http_error(404, Protocol::INVALID_REQUEST,
                                "Not found: #{request.path}")
        end

        case request.method
        when "POST" then handle_post(request)
        when "GET" then handle_get(request)
        when "DELETE" then handle_delete(request)
        else
          rpc_http_error(
            405, Protocol::INVALID_REQUEST,
            "Method #{request.method} is not allowed on the MCP endpoint",
            headers: { "Allow" => ALLOWED_METHODS }
          )
        end
      end

      private

      def handle_post(request)
        content_type = request.content_type
        if content_type && !content_type.strip.empty? && !request.json_body?
          return rpc_http_error(415, Protocol::INVALID_REQUEST,
                                "Content-Type must be application/json")
        end
        unless acceptable_post?(request)
          return rpc_http_error(406, Protocol::INVALID_REQUEST,
                                "Accept must include application/json")
        end

        parsed, parse_error = parse_body(request.body.to_s)
        return parse_error if parse_error
        return rpc_http_error(400, Protocol::INVALID_REQUEST, "Invalid Request") if parsed.nil?

        invalid = protocol_header_error(request)
        return invalid if invalid

        messages = parsed.is_a?(Array) ? parsed : [parsed]
        session_header = request.header(SESSION_HEADER)
        if session_header && !session_header.empty?
          handle_session_post(request, session_header, messages, parsed)
        elsif initialize_message?(messages)
          handle_new_session_post(messages, parsed)
        else
          rpc_http_error(
            400, Protocol::INVALID_REQUEST,
            "Missing #{SESSION_HEADER} header; send initialize first"
          )
        end
      end

      def parse_body(text)
        parsed = JSON.parse(text)
        if parsed.is_a?(Array)
          unless parsed.all?(Hash)
            return [nil, rpc_http_error(400, Protocol::INVALID_REQUEST,
                                        "Invalid Request: batch must contain JSON-RPC messages")]
          end

          if parsed.empty?
            return [nil, rpc_http_error(400, Protocol::INVALID_REQUEST,
                                        "Invalid Request: empty batch")]
          end
        elsif !parsed.is_a?(Hash)
          return [nil, rpc_http_error(400, Protocol::INVALID_REQUEST,
                                      "Invalid Request: message must be a JSON object")]
        end

        [parsed, nil]
      rescue JSON::ParserError, EncodingError => e
        [nil, rpc_http_error(400, Protocol::PARSE_ERROR,
                             "Parse error: #{e.message}")]
      end

      def acceptable_post?(request)
        accept = request.header("accept")
        return true if accept.nil? || accept.strip.empty?

        downcase_accept = accept.downcase
        downcase_accept.include?("application/json") || downcase_accept.include?("*/*")
      end

      def acceptable_stream?(request)
        accept = request.header("accept")
        return true if accept.nil? || accept.strip.empty?

        downcase_accept = accept.downcase
        downcase_accept.include?("text/event-stream") || downcase_accept.include?("*/*")
      end

      def protocol_header_error(request, session = nil)
        value = request.header(PROTOCOL_HEADER)
        return nil if value.nil? || value.strip.empty?

        version = value.strip
        unless @supported_versions.include?(version)
          return rpc_http_error(400, Protocol::INVALID_REQUEST,
                                "Unsupported #{PROTOCOL_HEADER}: #{version}")
        end
        if session&.protocol_version && version != session.protocol_version
          return rpc_http_error(
            400, Protocol::INVALID_REQUEST,
            "#{PROTOCOL_HEADER} #{version} does not match the session " \
            "protocol version #{session.protocol_version}"
          )
        end
        nil
      end

      def handle_session_post(request, session_header, messages, parsed)
        session = lookup_session(session_header)
        return rpc_http_error(404, SESSION_NOT_FOUND, "Session not found") unless session

        invalid = protocol_header_error(request, session)
        return invalid if invalid

        responses = session.mutex.synchronize do
          dispatch_messages(session, messages)
        end
        response = build_post_response(responses, parsed)
        response.headers[SESSION_HEADER] = session.id
        response
      end

      def handle_new_session_post(messages, parsed)
        session = build_session
        responses = dispatch_messages(session, messages)
        version = negotiated_initialize_version(messages, responses)
        session.protocol_version = version if version
        store_session(session)
        response = build_post_response(responses, parsed)
        response.headers[SESSION_HEADER] = session.id
        response
      end

      def dispatch_messages(session, messages)
        messages.filter_map do |message|
          session.dispatcher.handle(message)
        end
      end

      def build_post_response(responses, parsed)
        if responses.empty?
          HttpApi::Response.new(status: 202, headers: {}, body: "")
        elsif parsed.is_a?(Array)
          json_response(200, responses)
        else
          json_response(200, responses.first)
        end
      end

      def initialize_message?(messages)
        messages.any? do |message|
          message["method"] == "initialize" && message.key?("id")
        end
      end

      def negotiated_initialize_version(messages, responses)
        ids = messages.select do |message|
          message["method"] == "initialize" && message.key?("id")
        end.map { |message| message["id"] }
        response = responses.find do |item|
          item.is_a?(Hash) && ids.include?(item["id"]) &&
            item.dig("result", "protocolVersion")
        end
        response && response["result"]["protocolVersion"]
      end

      def handle_delete(request)
        session_header = request.header(SESSION_HEADER)
        if session_header.nil? || session_header.empty?
          return rpc_http_error(400, Protocol::INVALID_REQUEST,
                                "Missing #{SESSION_HEADER} header")
        end

        removed = @sessions_mutex.synchronize { @sessions.delete(session_header) }
        unless removed
          return rpc_http_error(404, SESSION_NOT_FOUND, "Session not found")
        end

        HttpApi::Response.new(status: 204, headers: {}, body: "")
      end

      def handle_get(request)
        session_header = request.header(SESSION_HEADER)
        if session_header.nil? || session_header.empty?
          return rpc_http_error(400, Protocol::INVALID_REQUEST,
                                "Missing #{SESSION_HEADER} header")
        end

        session = lookup_session(session_header)
        return rpc_http_error(404, SESSION_NOT_FOUND, "Session not found") unless session

        invalid = protocol_header_error(request, session)
        return invalid if invalid

        unless acceptable_stream?(request)
          return rpc_http_error(406, Protocol::INVALID_REQUEST,
                                "Accept must include text/event-stream")
        end

        stream_response(session.id)
      end

      def stream_response(session_id)
        keepalive = @sse_keepalive
        HttpApi::Stream.new(
          status: 200,
          headers: {
            "Content-Type" => "text/event-stream; charset=utf-8",
            "Cache-Control" => "no-cache",
            "MCP-Session-Id" => session_id,
            "X-Accel-Buffering" => "no",
          },
        ) do |io, server|
          stream_sse(io, server, session_id, keepalive)
        end
      end

      # Opens the SSE stream with an immediate comment (so a client sees
      # a live stream at once), then waits for the client to disconnect
      # or the server to stop, sending a keepalive comment periodically.
      def stream_sse(io, server, session_id, keepalive)
        io.write(": expressir mcp stream #{session_id}\n\n")
        io.flush
        last_write = monotonic
        loop do
          break if server.stopped?

          ready = io.wait_readable(STREAM_POLL_INTERVAL)
          if ready
            data = io.read_nonblock(1024, exception: false)
            break if data.nil?
          end
          next unless keepalive.positive?
          next if monotonic - last_write < keepalive

          io.write(": keepalive\n\n")
          io.flush
          last_write = monotonic
        end
      rescue IOError, SystemCallError
        nil
      end

      def build_session
        id = SecureRandom.hex(16)
        dispatcher = Dispatcher.new(
          registry: @registry_factory.call,
          version: @version,
          supported_versions: @supported_versions,
          fallback_version: @fallback_version,
        )
        Session.new(
          id: id, dispatcher: dispatcher, protocol_version: nil,
          mutex: Mutex.new, last_used: monotonic
        )
      end

      def store_session(session)
        @sessions_mutex.synchronize do
          if @sessions.size >= @max_sessions
            oldest = @sessions.min_by { |_, item| item.last_used }
            @sessions.delete(oldest[0]) if oldest
          end
          @sessions[session.id] = session
        end
      end

      def lookup_session(id)
        @sessions_mutex.synchronize do
          session = @sessions[id]
          session.last_used = monotonic if session
          session
        end
      end

      def json_response(status, payload, headers = {})
        HttpApi::Response.new(
          status: status,
          headers: {
            "Content-Type" => "application/json; charset=utf-8",
          }.merge(headers),
          body: JSON.generate(payload),
        )
      end

      def rpc_http_error(status, code, message, id: nil, headers: {})
        json_response(status, rpc_error_body(id, code, message), headers)
      end

      def rpc_error_body(id, code, message)
        {
          "jsonrpc" => Protocol::JSONRPC,
          "id" => id,
          "error" => { "code" => code, "message" => message },
        }
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
