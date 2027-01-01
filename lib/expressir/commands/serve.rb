# frozen_string_literal: true

require "thor"

module Expressir
  module Commands
    # `expressir serve` (expressir#1070): the HTTP JSON API over the
    # shared Expressir engine. Endpoints mirror the MCP tool surface
    # (/v1/parse, /v1/check, /v1/format, /v1/validate, /v1/evaluate,
    # /v1/compare, /v1/interop, /v1/p28, /v1/receipt,
    # /v1/schema/inventory), plus GET /v1/health and GET /openapi.json.
    # Loopback-only by default; optional bearer token via --token-env.
    class Serve < Base
      DEFAULT_PORT = 8080

      def run
        server = build_server
        HttpOptions.run_server(server) do |bound|
          say "expressir serve listening on #{bound.url} " \
              "(OpenAPI: #{bound.url}/openapi.json)"
        end
        say "expressir serve stopped"
        nil
      end

      # The configured (unbound) HTTP API server; #run binds and serves it.
      def build_server
        HttpOptions.build_server(
          options,
          handler: Expressir::HttpApi::App.new,
          default_port: DEFAULT_PORT,
          public_paths: [Expressir::HttpApi::App::HEALTH_ROUTE],
        )
      end
    end
  end
end
