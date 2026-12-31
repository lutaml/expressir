# frozen_string_literal: true

require "json"

module Expressir
  module Mcp
    # The MCP stdio server: newline-delimited JSON-RPC 2.0 on the input
    # and output streams. Implements initialize, ping, tools/list and
    # tools/call; notifications (such as notifications/initialized) are
    # accepted silently. Tool execution errors are tool results with
    # `isError: true`; transport and dispatch errors are JSON-RPC errors.
    # Nothing is ever written to the output stream except protocol
    # messages: engine writes to $stdout during a tool call are routed to
    # $stderr.
    class Server
      INSTRUCTIONS = "Deterministic EXPRESS (ISO 10303-11) and STEP " \
                     "(ISO 10303-21/28) engine tools: parse, check, format, " \
                     "evaluate, validate populations, xref, compare, patch, " \
                     "interop exports, P28 bindings, remarks, incremental " \
                     "edit sessions, coverage, concat/flatten and LSP " \
                     "symbols/inventory/rename edits."

      def initialize(input: $stdin, output: $stdout, registry: ToolRegistry.new,
                     version: Expressir::Version::VERSION)
        @input = input
        @output = output
        @registry = registry
        @version = version
      end

      # Runs the stdio loop until the input closes; returns the exit code.
      def run
        while (line = @input.gets)
          handle_line(line)
        end
        0
      rescue Interrupt
        0
      end

      private

      def handle_line(line)
        text = line.to_s.strip
        return if text.empty?

        begin
          message = JSON.parse(text)
        rescue JSON::ParserError => e
          write(error_response(nil, Protocol::PARSE_ERROR,
                               "Parse error: #{e.message}"))
          return
        end
        dispatch(message)
      end

      def dispatch(message)
        unless message.is_a?(Hash)
          write(error_response(nil, Protocol::INVALID_REQUEST,
                               "Invalid Request: message must be a JSON object"))
          return
        end
        id = message["id"]
        unless message["jsonrpc"] == Protocol::JSONRPC &&
            message["method"].is_a?(String)
          write(error_response(id, Protocol::INVALID_REQUEST,
                               "Invalid Request"))
          return
        end
        # Notifications (no id): accepted silently, no response.
        return unless message.key?("id")

        dispatch_request(message["method"], message["params"], id)
      end

      def dispatch_request(method, params, id)
        case method
        when "initialize"
          write(success(id, initialize_result(params)))
        when "ping"
          write(success(id, {}))
        when "tools/list"
          write(success(id, { "tools" => @registry.list }))
        when "tools/call"
          handle_tools_call(id, params)
        else
          write(error_response(id, Protocol::METHOD_NOT_FOUND,
                               "Method not found: #{method}"))
        end
      end

      def handle_tools_call(id, params)
        unless params.is_a?(Hash)
          write(error_response(id, Protocol::INVALID_PARAMS,
                               "tools/call params must be an object"))
          return
        end
        name = params["name"]
        unless name.is_a?(String) && !name.empty?
          write(error_response(id, Protocol::INVALID_PARAMS,
                               "tools/call requires a tool name"))
          return
        end
        arguments = params.key?("arguments") ? params["arguments"] : {}
        unless arguments.is_a?(Hash)
          write(error_response(id, Protocol::INVALID_PARAMS,
                               "tools/call arguments must be an object"))
          return
        end
        unless @registry.tool?(name)
          write(error_response(id, Protocol::INVALID_PARAMS,
                               "Unknown tool: #{name}"))
          return
        end
        result = redirect_stdout { @registry.call(name, arguments) }
        write(success(id, result))
      end

      def initialize_result(params)
        params = {} unless params.is_a?(Hash)
        requested = params["protocolVersion"]
        version = if Protocol::SUPPORTED_VERSIONS.include?(requested)
                    requested
                  else
                    Protocol::LATEST_VERSION
                  end
        {
          "protocolVersion" => version,
          "capabilities" => { "tools" => { "listChanged" => false } },
          "serverInfo" => { "name" => "expressir", "version" => @version },
          "instructions" => INSTRUCTIONS,
        }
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

      def write(message)
        @output.write(JSON.generate(message))
        @output.write("\n")
        @output.flush if @output.respond_to?(:flush)
      end

      # Engine code that writes to stdout during a tool call must not
      # corrupt the JSON-RPC stream: route $stdout to $stderr for the
      # duration of the call.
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
