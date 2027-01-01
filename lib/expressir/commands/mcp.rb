# frozen_string_literal: true

require "thor"

module Expressir
  module Commands
    # `expressir mcp` (expressir#1039): the Model Context Protocol
    # server. The default transport is newline-delimited JSON-RPC 2.0 on
    # stdin/stdout; `--http` serves the same tool registry over the MCP
    # Streamable HTTP transport at `/mcp` (expressir#1070).
    class Mcp < Base
      DEFAULT_HTTP_PORT = 8081

      def run
        if options[:http]
          server = build_http_server
          HttpOptions.run_server(server) do |bound|
            say "expressir mcp --http listening on #{bound.url} " \
                "(MCP endpoint: #{bound.url}/mcp)"
          end
          say "expressir mcp --http stopped"
        else
          Expressir::Mcp::Server.new(input: $stdin, output: $stdout).run
        end
        nil
      end

      # The configured (unbound) Streamable HTTP server for --http.
      def build_http_server
        HttpOptions.build_server(
          options,
          handler: Expressir::Mcp::HttpTransport.new,
          default_port: DEFAULT_HTTP_PORT,
        )
      end
    end
  end
end
