# frozen_string_literal: true

require "json"

module Expressir
  # Model Context Protocol (MCP) server over stdio (expressir#1039): a
  # newline-delimited JSON-RPC 2.0 transport answering initialize,
  # ping, tools/list and tools/call with deterministic engine tools over
  # the full Expressir surface (parse, check, format, evaluate,
  # population validation, xref, compare, patch, interop exports, P28
  # bindings, remarks, incremental sessions, coverage, concat/flatten
  # and the LSP engines).
  module Mcp
    autoload :Protocol, "#{__dir__}/mcp/protocol"
    autoload :ToolError, "#{__dir__}/mcp/tool_error"
    autoload :Tool, "#{__dir__}/mcp/tool"
    autoload :Inputs, "#{__dir__}/mcp/inputs"
    autoload :Values, "#{__dir__}/mcp/values"
    autoload :Inventory, "#{__dir__}/mcp/inventory"
    autoload :Xref, "#{__dir__}/mcp/xref"
    autoload :RenameEdits, "#{__dir__}/mcp/rename_edits"
    autoload :Tools, "#{__dir__}/mcp/tools"
    autoload :ToolRegistry, "#{__dir__}/mcp/tool_registry"
    autoload :Dispatcher, "#{__dir__}/mcp/dispatcher"
    autoload :Server, "#{__dir__}/mcp/server"
    autoload :HttpTransport, "#{__dir__}/mcp/http_transport"
  end
end
