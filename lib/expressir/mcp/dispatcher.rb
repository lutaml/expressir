# frozen_string_literal: true

require "json"

module Expressir
  module Mcp
    # Transport-agnostic MCP JSON-RPC 2.0 dispatcher: initialize, ping,
    # tools/list and tools/call over one ToolRegistry. The stdio server
    # and the Streamable HTTP transport both drive this class, so the
    # two transports answer identically for the same messages.
    #
    # `handle(message)` returns the response Hash for a request, or nil
    # for a notification (a valid envelope without an `id`). Tool
    # execution errors are `isError: true` tool results; transport and
    # dispatch errors are JSON-RPC error envelopes.
    class Dispatcher
      attr_reader :registry, :version

      def initialize(registry: ToolRegistry.new,
                     version: Expressir::Version::VERSION,
                     supported_versions: Protocol::SUPPORTED_VERSIONS,
                     fallback_version: Protocol::LATEST_VERSION,
                     redirect_stdout: false)
        @registry = registry
        @version = version
        @supported_versions = supported_versions
        @fallback_version = fallback_version
        @redirect_stdout = redirect_stdout
      end

      # Parses one JSON text and dispatches it; malformed JSON becomes a
      # JSON-RPC parse error response.
      def handle_text(text)
        handle(JSON.parse(text))
      rescue JSON::ParserError => e
        error_response(nil, Protocol::PARSE_ERROR, "Parse error: #{e.message}")
      end

      def handle(message)
        unless message.is_a?(Hash)
          return error_response(
            nil, Protocol::INVALID_REQUEST,
            "Invalid Request: message must be a JSON object"
          )
        end

        id = message["id"]
        unless message["jsonrpc"] == Protocol::JSONRPC &&
            message["method"].is_a?(String)
          return error_response(id, Protocol::INVALID_REQUEST, "Invalid Request")
        end
        # Notifications (no id): accepted silently, no response.
        return nil unless message.key?("id")

        dispatch_request(message["method"], message["params"], id)
      end

      def initialize_result(params)
        params = {} unless params.is_a?(Hash)
        version = negotiate_version(params["protocolVersion"])
        {
          "protocolVersion" => version,
          "capabilities" => { "tools" => { "listChanged" => false } },
          "serverInfo" => { "name" => "expressir", "version" => @version },
          "instructions" => Protocol::INSTRUCTIONS,
        }
      end

      private

      def negotiate_version(requested)
        Protocol.negotiate(
          requested, supported: @supported_versions,
                     fallback: @fallback_version
        )
      end

      def dispatch_request(method, params, id)
        case method
        when "initialize"
          success(id, initialize_result(params))
        when "ping"
          success(id, {})
        when "tools/list"
          success(id, { "tools" => @registry.list })
        when "tools/call"
          handle_tools_call(id, params)
        else
          error_response(id, Protocol::METHOD_NOT_FOUND,
                         "Method not found: #{method}")
        end
      end

      def handle_tools_call(id, params)
        unless params.is_a?(Hash)
          return error_response(id, Protocol::INVALID_PARAMS,
                                "tools/call params must be an object")
        end
        name = params["name"]
        unless name.is_a?(String) && !name.empty?
          return error_response(id, Protocol::INVALID_PARAMS,
                                "tools/call requires a tool name")
        end
        arguments = params.key?("arguments") ? params["arguments"] : {}
        unless arguments.is_a?(Hash)
          return error_response(id, Protocol::INVALID_PARAMS,
                                "tools/call arguments must be an object")
        end
        unless @registry.tool?(name)
          return error_response(id, Protocol::INVALID_PARAMS,
                                "Unknown tool: #{name}")
        end

        result = run_tool(name, arguments)
        success(id, result)
      end

      def run_tool(name, arguments)
        if @redirect_stdout
          redirect_stdout { @registry.call(name, arguments) }
        else
          @registry.call(name, arguments)
        end
      end

      def success(id, result)
        { "jsonrpc" => Protocol::JSONRPC, "id" => id, "result" => result }
      end

      def error_response(id, code, message)
        {
          "jsonrpc" => Protocol::JSONRPC,
          "id" => id,
          "error" => { "code" => code, "message" => message },
        }
      end

      # Engine code that writes to stdout during a tool call must not
      # corrupt the stdio JSON-RPC stream: route $stdout to $stderr for
      # the duration of the call. Only the single-threaded stdio server
      # enables this; the threaded HTTP transports answer on sockets and
      # never touch $stdout.
      def redirect_stdout
        original = $stdout
        $stdout = $stderr
        yield
      ensure
        $stdout = original
      end
    end
  end
end
