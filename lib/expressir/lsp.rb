# frozen_string_literal: true

module Expressir
  # Language Server Protocol support: stdio JSON-RPC transport, open
  # documents, and the workspace view that resolves across schemas.
  module Lsp
    autoload :Completion, "#{__dir__}/lsp/completion"
    autoload :Document, "#{__dir__}/lsp/document"
    autoload :SemanticTokens, "#{__dir__}/lsp/semantic_tokens"
    autoload :SourceScanner, "#{__dir__}/lsp/source_scanner"
    autoload :Syntax, "#{__dir__}/lsp/syntax"
    autoload :Workspace, "#{__dir__}/lsp/workspace"
    autoload :Server, "#{__dir__}/lsp/server"
  end
end
