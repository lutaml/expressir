# frozen_string_literal: true

module Expressir
  # HTTP service tier (expressir#1070): a dependency-free (Ruby stdlib
  # only) HTTP/1.1 server and the JSON API application that mirrors the
  # MCP tool surface, plus the committed OpenAPI 3.1 contract served at
  # GET /openapi.json.
  module HttpApi
    autoload :Error, "#{__dir__}/http_api/error"
    autoload :Request, "#{__dir__}/http_api/request"
    autoload :Response, "#{__dir__}/http_api/response"
    autoload :Stream, "#{__dir__}/http_api/stream"
    autoload :Server, "#{__dir__}/http_api/server"
    autoload :OpenApi, "#{__dir__}/http_api/open_api"
    autoload :App, "#{__dir__}/http_api/app"
    autoload :RateLimiter, "#{__dir__}/http_api/rate_limiter"
    autoload :ServiceConfig, "#{__dir__}/http_api/service_config"
  end
end
