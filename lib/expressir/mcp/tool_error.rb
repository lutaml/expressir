# frozen_string_literal: true

module Expressir
  module Mcp
    # A tool input or precondition failure. The server reports it as a
    # tool result with `isError: true` rather than a JSON-RPC error.
    class ToolError < StandardError; end
  end
end
