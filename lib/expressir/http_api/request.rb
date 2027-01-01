# frozen_string_literal: true

module Expressir
  module HttpApi
    # One parsed HTTP request: method, path (without query), raw query,
    # HTTP version, lower-cased headers, body text and peer address.
    # The server stamps #tenant when the request authenticated through a
    # token map (hosted service, expressir#1098).
    class Request
      attr_reader :method, :path, :query, :version, :headers, :body, :remote_addr
      attr_accessor :tenant

      def initialize(method:, path:, query: nil, version: "HTTP/1.1",
                     headers: {}, body: "", remote_addr: nil, tenant: nil)
        @method = method
        @path = path
        @query = query
        @version = version
        @headers = headers
        @body = body
        @remote_addr = remote_addr
        @tenant = tenant
      end

      # Header lookup with an HTTP case-insensitive name.
      def header(name)
        @headers[name.to_s.downcase]
      end

      def content_type
        header("content-type")
      end

      # True when the Content-Type is application/json (parameters
      # allowed) or a +json structured-syntax suffix media type.
      def json_body?
        type = content_type.to_s.split(";", 2).first.to_s.strip.downcase
        type == "application/json" || type.match?(%r{\Aapplication/[\w.+-]+\+json\z})
      end
    end
  end
end
