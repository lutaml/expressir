# frozen_string_literal: true

module Expressir
  module Mcp
    # MCP protocol constants: the JSON-RPC 2.0 envelope, the MCP
    # protocol versions this server speaks and the JSON-RPC error codes.
    module Protocol
      JSONRPC = "2.0"
      # The version answered when a client requests one we do not know;
      # a known requested version is echoed in the initialize result.
      LATEST_VERSION = "2025-03-26"
      SUPPORTED_VERSIONS = ["2025-03-26", "2024-11-05"].freeze

      PARSE_ERROR = -32700
      INVALID_REQUEST = -32600
      METHOD_NOT_FOUND = -32601
      INVALID_PARAMS = -32602
      INTERNAL_ERROR = -32603
    end
  end
end
