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
      PROTOCOL_VERSIONS = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"].freeze
      SUPPORTED_VERSIONS = PROTOCOL_VERSIONS
      # Streamable HTTP was introduced in 2025-03-26; a client that
      # opens the HTTP transport naming an older version negotiates the
      # newest HTTP-capable fallback instead.
      STREAMABLE_HTTP_VERSIONS = ["2025-03-26", "2025-06-18", "2025-11-25"].freeze

      INSTRUCTIONS = "Deterministic EXPRESS (ISO 10303-11) and STEP " \
                     "(ISO 10303-21/28) engine tools: parse, check, format, " \
                     "evaluate, validate populations, xref, compare, patch, " \
                     "interop exports, P28 bindings, remarks, incremental " \
                     "edit sessions, coverage, concat/flatten and LSP " \
                     "symbols/inventory/rename edits."

      PARSE_ERROR = -32700
      INVALID_REQUEST = -32600
      METHOD_NOT_FOUND = -32601
      INVALID_PARAMS = -32602
      INTERNAL_ERROR = -32603

      # Chooses the protocol version echoed in an initialize result:
      # the requested version when supported, the fallback otherwise.
      def self.negotiate(requested, supported: SUPPORTED_VERSIONS,
                         fallback: LATEST_VERSION)
        supported.include?(requested) ? requested : fallback
      end
    end
  end
end
