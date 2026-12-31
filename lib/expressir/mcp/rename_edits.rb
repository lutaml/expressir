# frozen_string_literal: true

module Expressir
  module Mcp
    # LSP navigation engines for the MCP tools: the document inventory
    # (declarations and resolved references) and the rename edit rows.
    # Both ride the native core engine when the extension binds it and
    # fall back to a Ruby walk of the parsed model with the same rows.
    module RenameEdits
      INVENTORY_PATH = "document.exp"

      module_function

      def inventory(source)
        core = Expressir::Express::Core
        return core.lsp_inventory(source) if core.bind?(:lsp_inventory)

        ruby_inventory(source)
      end

      def rename_rows(source, symbol_path)
        core = Expressir::Express::Core
        return core.lsp_rename_edits(source, symbol_path) if core.bind?(:lsp_rename_edits)

        ruby_rename_rows(ruby_inventory(source), symbol_path)
      end

      def ruby_inventory(source)
        model = Expressir::Express::Parser.from_exp(
          source, include_source: true, skip_references: true
        )
        model.path = INVENTORY_PATH
        Inputs.model_schemas(model).each do |schema|
          schema.file ||= INVENTORY_PATH
        end
        model.wire_parents
        Expressir::Express::ResolveReferencesModelVisitor.new.visit(model)
        nodes = Expressir::Lsp::Document::Collector.new.tap do |collector|
          collector.visit(model)
        end.nodes
        declarations = []
        references = []
        nodes.each do |node|
          if node.is_a?(Expressir::Model::References::SimpleReference)
            next unless node.id

            references << {
              "sel_start" => name_offset(node, source),
              "offset" => node.source_offset,
              "id" => node.id.to_s,
              "base_path" => node.base_path,
            }
          elsif Expressir::Lsp::Document::SYMBOL_KINDS.key?(node.class) &&
              node.respond_to?(:id) && node.id
            declarations << {
              "id" => node.id.to_s,
              "class" => node.class.name,
              "sel_start" => name_offset(node, source),
              "path" => node.path,
            }
          end
        end
        { "declarations" => declarations, "references" => references }
      end

      def ruby_rename_rows(inventory, symbol_path)
        target_id = nil
        edits = []
        Array(inventory["declarations"]).each do |declaration|
          next unless declaration["path"] == symbol_path

          target_id = declaration["id"]
          edits << {
            "sel_start" => declaration["sel_start"],
            "sel_len" => declaration["id"].to_s.bytesize,
          }
        end
        Array(inventory["references"]).each do |reference|
          matches = target_id && reference["id"] &&
            reference["id"].casecmp(target_id).zero?
          next unless reference["base_path"] == symbol_path && matches

          edits << {
            "sel_start" => reference["sel_start"],
            "sel_len" => reference["id"].to_s.bytesize,
          }
        end
        edits.sort_by! { |edit| edit["sel_start"].to_i }
        edits.uniq! { |edit| edit["sel_start"] }
        edits
      end

      # The Document#name_offset convention: Attributes select from the
      # capture start; everything else searches for the identifier in the
      # 1024-byte window after the capture start.
      def name_offset(node, source)
        offset = node.source_offset.to_i
        return offset if node.is_a?(Expressir::Model::Declarations::Attribute)

        if node.respond_to?(:id) && node.id
          window = source.byteslice(offset, 1024).to_s
          match = /\b#{Regexp.escape(node.id.to_s)}\b/i.match(window)
          return offset + match.pre_match.bytesize if match
        end
        offset
      end
    end
  end
end
