# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `lsp_inventory`: declarations and resolved references of an
      # EXPRESS document (the LSP navigation inventory).
      class LspInventory < Tool
        define(
          name: "lsp_inventory",
          description: "Return the LSP navigation inventory of an EXPRESS " \
                       "document: declarations (id, _class, sel_start byte, " \
                       "dotted path) and references (sel_start byte, source " \
                       "offset, id, resolved base_path). Uses the native " \
                       "inventory engine when available and a Ruby model walk " \
                       "otherwise; declaration paths are rooted at " \
                       "'document.exp'.",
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
          source, = Inputs.source_and_path(args)
          Expressir::Mcp::RenameEdits.inventory(source)
        end
      end
    end
  end
end
