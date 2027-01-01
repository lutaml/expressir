# frozen_string_literal: true

require "json"

module Expressir
  module HttpApi
    # The REST JSON application behind `expressir serve` (expressir#1070).
    #
    # Every POST tool endpoint mirrors one MCP tool with the same
    # argument names and the same result object, resolved through the
    # shared Mcp::ToolRegistry so the HTTP and MCP surfaces cannot drift.
    # GET /v1/health reports liveness and GET /openapi.json serves the
    # committed OpenAPI 3.1 document. POST /v1/validate selects one of
    # the three population validators with a `mode` field; POST
    # /v1/receipt emits the canonical validation receipt for server-side
    # EXPRESS files or inline `sources`; POST /v1/check accepts
    # `format: "sarif"` for a SARIF 2.1.0 report.
    #
    # With allow_file_paths: false (the hosted validation service,
    # expressir#1098) every server-side path input is rejected and only
    # inline source content is accepted.
    class App
      TOOL_ROUTES = {
        "/v1/parse" => "parse_schema",
        "/v1/check" => "check",
        "/v1/format" => "format",
        "/v1/evaluate" => "evaluate",
        "/v1/compare" => "compare",
        "/v1/interop" => "interop",
        "/v1/p28" => "p28",
        "/v1/schema/inventory" => "schema_inventory",
      }.freeze
      VALIDATE_ROUTE = "/v1/validate"
      VALIDATE_MODES = {
        "exchange" => "validate_population",
        "semantic" => "validate_population_semantic",
        "typing" => "type_population",
      }.freeze
      CHECK_ROUTE = "/v1/check"
      CHECK_FORMATS = %w[json sarif].freeze
      RECEIPT_ROUTE = "/v1/receipt"
      HEALTH_ROUTE = "/v1/health"
      OPENAPI_ROUTE = "/openapi.json"
      GET_ROUTES = [HEALTH_ROUTE, OPENAPI_ROUTE].freeze
      POST_ROUTES = (TOOL_ROUTES.keys + [VALIDATE_ROUTE, RECEIPT_ROUTE]).freeze
      PATHS = (GET_ROUTES + POST_ROUTES).freeze
      JSON_HEADERS = { "Content-Type" => "application/json; charset=utf-8" }.freeze
      SARIF_HEADERS = { "Content-Type" => "application/sarif+json; charset=utf-8" }.freeze
      # Request fields that name files on the server host. `artifact_path`
      # is deliberately absent: it is a SARIF label, not a file read.
      PATH_INPUT_KEYS = %w[
        path paths schema_path population_path base_path revised_path
        xml_path configuration_path patch_path symbol_path manifest stepmod
        sign_key
      ].freeze

      def initialize(registry: Expressir::Mcp::ToolRegistry.new,
                     openapi_path: OpenApi::DEFAULT_PATH,
                     version: Expressir::Version::VERSION,
                     allow_file_paths: true)
        @registry = registry
        @openapi = OpenApi.load(openapi_path)
        @version = version
        @allow_file_paths = allow_file_paths
      end

      def call(request)
        method = request.method.to_s.upcase
        method = "GET" if method == "HEAD"
        path = request.path
        allowed = allowed_methods(path)
        raise Error.not_found("No such endpoint: #{path}") if allowed.empty?

        unless allowed.include?(method)
          raise Error.method_not_allowed(
            allowed, "Method #{request.method} is not allowed for #{path}"
          )
        end

        method == "GET" ? get(path) : post(path, request)
      rescue HttpApi::Error
        raise
      rescue Expressir::Mcp::ToolError, Expressir::UsageError, Expressir::ReceiptError => e
        error(400, "invalid_input", e.message, type: e.class.name)
      rescue Expressir::Express::Error::ExpressError, Expressir::Error => e
        error(422, "engine_error", e.message, type: e.class.name)
      end

      private

      def allowed_methods(path)
        return ["GET", "HEAD"] if GET_ROUTES.include?(path)
        return ["POST"] if POST_ROUTES.include?(path)

        []
      end

      def get(path)
        case path
        when HEALTH_ROUTE then health
        when OPENAPI_ROUTE then openapi
        else raise Error.not_found("No such endpoint: #{path}")
        end
      end

      def post(path, request)
        body = json_object(request)
        reject_path_inputs!(body)
        case path
        when RECEIPT_ROUTE
          receipt(body)
        when VALIDATE_ROUTE
          validate_endpoint(body)
        when CHECK_ROUTE
          check_endpoint(body)
        else
          call_tool(TOOL_ROUTES.fetch(path), body)
        end
      end

      def reject_path_inputs!(body)
        return if @allow_file_paths

        key = PATH_INPUT_KEYS.find do |name|
          body.key?(name) && !body[name].nil?
        end
        return unless key

        raise Error.invalid_input(
          "server-side path input '#{key}' is disabled on this hosted " \
          "service; send inline source content instead",
        )
      end

      def health
        json_response(
          200,
          "status" => "ok", "service" => "expressir", "version" => @version,
        )
      end

      def openapi
        Response.new(status: 200, headers: JSON_HEADERS.dup, body: @openapi.to_json)
      end

      def validate_endpoint(body)
        mode = body.key?("mode") ? body["mode"] : "exchange"
        unless mode.is_a?(String) && VALIDATE_MODES.key?(mode)
          raise Error.invalid_input(
            "mode must be one of: #{VALIDATE_MODES.keys.join(', ')}",
          )
        end

        arguments = body.except("mode")
        call_tool(VALIDATE_MODES.fetch(mode), arguments)
      end

      def check_endpoint(body)
        format = body.key?("format") ? body["format"] : "json"
        unless format.is_a?(String) && CHECK_FORMATS.include?(format)
          raise Error.invalid_input(
            "format must be one of: #{CHECK_FORMATS.join(', ')}",
          )
        end

        payload = call_tool_result("check", body)
        headers = (format == "sarif" ? SARIF_HEADERS : JSON_HEADERS).dup
        Response.new(status: 200, headers: headers, body: JSON.generate(payload))
      end

      def receipt(body)
        sources = receipt_sources(body)
        json = if sources
                 Expressir::ValidationReceipt.generate_sources(
                   sources,
                   dialect: receipt_dialect(body),
                   timestamp: receipt_boolean(body, "timestamp", false),
                   sign_key: receipt_string(body, "sign_key"),
                 )
               else
                 Expressir::ValidationReceipt.generate(
                   receipt_paths(body),
                   dialect: receipt_dialect(body),
                   timestamp: receipt_boolean(body, "timestamp", false),
                   sign_key: receipt_string(body, "sign_key"),
                 )
               end
        Response.new(status: 200, headers: JSON_HEADERS.dup, body: json)
      end

      def call_tool(name, arguments)
        json_response(200, call_tool_result(name, arguments))
      end

      def call_tool_result(name, arguments)
        tool = @registry.tool(name)
        raise Error.internal("unknown tool: #{name}") unless tool

        tool.call(arguments)
      end

      def json_object(request)
        check_content_type(request)
        text = request.body.to_s
        return {} if text.strip.empty?

        parsed = JSON.parse(text)
        unless parsed.is_a?(Hash)
          raise Error.bad_request("Request body must be a JSON object")
        end

        parsed
      rescue JSON::ParserError, EncodingError => e
        raise Error.new(status: 400, code: "invalid_json",
                        message: "Request body is not valid JSON: #{e.message}")
      end

      def check_content_type(request)
        type = request.content_type
        return if type.nil? || type.strip.empty?
        return if request.json_body?

        raise Error.unsupported_media_type("Content-Type must be application/json")
      end

      def receipt_sources(body)
        return nil unless body.key?("sources") && !body["sources"].nil?

        if body.key?("paths") || body.key?("path")
          raise Error.invalid_input(
            "provide either sources or path/paths, not both",
          )
        end

        body["sources"]
      end

      def receipt_paths(body)
        if body.key?("paths")
          paths = body["paths"]
          unless paths.is_a?(Array) && !paths.empty? &&
              paths.all? { |item| item.is_a?(String) && !item.empty? }
            raise Error.invalid_input(
              "paths must be a non-empty array of EXPRESS file paths",
            )
          end

          paths
        elsif body.key?("path")
          path = body["path"]
          unless path.is_a?(String) && !path.empty?
            raise Error.invalid_input("path must be an EXPRESS file path")
          end

          [path]
        else
          raise Error.invalid_input(
            "provide sources (inline EXPRESS sources), paths or path",
          )
        end
      end

      def receipt_dialect(body)
        return nil unless body.key?("dialect") && !body["dialect"].nil?

        dialect = body["dialect"]
        raise Error.invalid_input("dialect must be a string") unless dialect.is_a?(String)

        dialect
      end

      def receipt_boolean(body, key, default)
        return default unless body.key?(key)

        value = body[key]
        unless [true, false].include?(value)
          raise Error.invalid_input("#{key} must be a boolean")
        end

        value
      end

      def receipt_string(body, key)
        return nil unless body.key?(key) && !body[key].nil?

        value = body[key]
        raise Error.invalid_input("#{key} must be a string") unless value.is_a?(String)

        value
      end

      def json_response(status, payload)
        Response.new(status: status, headers: JSON_HEADERS.dup,
                     body: JSON.generate(payload))
      end

      def error(status, code, message, headers: {}, type: nil)
        payload = { "code" => code, "message" => message }
        payload["type"] = type if type
        Response.new(
          status: status,
          headers: JSON_HEADERS.merge(headers),
          body: JSON.generate("error" => payload),
        )
      end
    end
  end
end
