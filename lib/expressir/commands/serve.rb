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
    # `--config FILE` (or EXPRESSIR_SERVE_CONFIG) loads the hosted
    # validation service configuration (expressir#1098): token-per-tenant
    # auth, per-tenant rate limiting and hosted mode (no server-host
    # path inputs).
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
        config = load_config
        handler = Expressir::HttpApi::App.new(
          allow_file_paths: !(config && config.hosted?),
        )
        HttpOptions.build_server(
          options,
          handler: handler,
          default_port: DEFAULT_PORT,
          public_paths: [Expressir::HttpApi::App::HEALTH_ROUTE],
          config: config,
        )
      end

      private

      def load_config
        Expressir::HttpApi::ServiceConfig.resolve(options)
      rescue Expressir::HttpApi::ServiceConfig::ConfigError => e
        raise Thor::Error, e.message
      end
    end
  end
end
