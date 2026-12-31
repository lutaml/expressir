# frozen_string_literal: true

module Expressir
  module Commands
    # `expressir mcp` (expressir#1039): the Model Context Protocol
    # server over stdio — newline-delimited JSON-RPC 2.0 on stdin/stdout
    # exposing the Expressir engine as MCP tools.
    class Mcp < Base
      def run
        Expressir::Mcp::Server.new(input: $stdin, output: $stdout).run
        nil
      end
    end
  end
end
