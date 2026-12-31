# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `lsp_symbols`: document symbols of an EXPRESS document in the LSP
      # DocumentSymbol shape (name, kind, range, selectionRange).
      class LspSymbols < Tool
        define(
          name: "lsp_symbols",
          description: "List the document symbols of an EXPRESS document as LSP " \
                       "DocumentSymbol objects (name, kind, range, " \
                       "selectionRange) in source order: schemas, entities, " \
                       "types, functions, procedures, rules, constants, " \
                       "attributes and variables. Uses the native symbols " \
                       "engine when available.",
          schema: {
            "type" => "object",
            "properties" => {
              "source" => { "type" => "string",
                            "description" => "EXPRESS source text (alternative to path)" },
              "path" => { "type" => "string",
                          "description" => "Path to an EXPRESS file (alternative to source)" },
            },
            "anyOf" => [
              { "required" => ["source"] },
              { "required" => ["path"] },
            ],
          },
        )

        private

        def perform(args)
          source, path = Inputs.source_and_path(args)
          document = Expressir::Lsp::Document.new(
            uri: "file://#{path}", text: source, path: path,
          )
          if document.parse_error
            raise ToolError, "parse error: #{document.parse_error.message}"
          end

          { "symbols" => document.symbols }
        end
      end
    end
  end
end
