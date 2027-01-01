# frozen_string_literal: true

module Expressir
  module HttpApi
    # A failure carrying its HTTP status, stable machine code and any
    # response headers (Allow, WWW-Authenticate). The REST JSON body shape
    # is `{"error": {"code": ..., "message": _, "type": ...}}`.
    class Error < Expressir::Error
      attr_reader :status, :code, :headers

      def initialize(status:, code:, message:, headers: {})
        @status = status
        @code = code
        @headers = headers
        super(message)
      end

      class << self
        def bad_request(message, code: "invalid_request")
          new(status: 400, code: code, message: message)
        end

        def invalid_input(message)
          new(status: 400, code: "invalid_input", message: message)
        end

        def not_found(message = "Not found")
          new(status: 404, code: "not_found", message: message)
        end

        def method_not_allowed(allowed, message = "Method not allowed")
          new(status: 405, code: "method_not_allowed", message: message,
              headers: { "Allow" => Array(allowed).join(", ") })
        end

        def unauthorized(message = "Missing or invalid bearer token")
          new(status: 401, code: "unauthorized", message: message,
              headers: { "WWW-Authenticate" => "Bearer" })
        end

        def forbidden_origin(origin)
          new(status: 403, code: "forbidden_origin",
              message: "Origin not allowed: #{origin}")
        end

        def rate_limited(retry_after, limit: nil, remaining: 0, reset: nil)
          headers = { "Retry-After" => retry_after.to_s }
          headers["RateLimit-Limit"] = limit.to_s unless limit.nil?
          headers["RateLimit-Remaining"] = remaining.to_s unless remaining.nil?
          headers["RateLimit-Reset"] = reset.to_s unless reset.nil?
          new(status: 429, code: "rate_limited",
              message: "Rate limit exceeded; retry after #{retry_after} seconds",
              headers: headers)
        end

        def payload_too_large(limit)
          new(status: 413, code: "payload_too_large",
              message: "Request body exceeds the maximum size of #{limit} bytes")
        end

        def unsupported_media_type(message)
          new(status: 415, code: "unsupported_media_type", message: message)
        end

        def request_timeout(seconds)
          new(status: 408, code: "request_timeout",
              message: "Request was not received within #{seconds} seconds")
        end

        def headers_too_large(message = "Request headers exceed the accepted size")
          new(status: 431, code: "headers_too_large", message: message)
        end

        def execution_timeout(seconds)
          new(status: 504, code: "timeout",
              message: "Request execution exceeded #{seconds} seconds")
        end

        def internal(message)
          new(status: 500, code: "internal_error", message: message)
        end
      end
    end
  end
end
