# frozen_string_literal: true

module Expressir
  # Language Server Protocol support: stdio JSON-RPC transport, open
  # documents, and the workspace view that resolves across schemas.
  module Lsp
    autoload :Callables, "#{__dir__}/lsp/callables"
    autoload :CallHierarchy, "#{__dir__}/lsp/call_hierarchy"
    autoload :CallSyntax, "#{__dir__}/lsp/call_syntax"
    autoload :CodeActions, "#{__dir__}/lsp/code_actions"
    autoload :CodeLens, "#{__dir__}/lsp/code_lens"
    autoload :Completion, "#{__dir__}/lsp/completion"
    autoload :Document, "#{__dir__}/lsp/document"
    autoload :DocumentLinks, "#{__dir__}/lsp/document_links"
    autoload :Formatting, "#{__dir__}/lsp/formatting"
    autoload :InlayHints, "#{__dir__}/lsp/inlay_hints"
    autoload :Ranges, "#{__dir__}/lsp/ranges"
    autoload :SelectionRanges, "#{__dir__}/lsp/selection_ranges"
    autoload :SemanticTokens, "#{__dir__}/lsp/semantic_tokens"
    autoload :SignatureHelp, "#{__dir__}/lsp/signature_help"
    autoload :SourceScanner, "#{__dir__}/lsp/source_scanner"
    autoload :Syntax, "#{__dir__}/lsp/syntax"
    autoload :Workspace, "#{__dir__}/lsp/workspace"
    autoload :Server, "#{__dir__}/lsp/server"
  end
end
