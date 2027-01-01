# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `lsp_rename_edits`: the edits that rename one declaration and its
      # references in an EXPRESS document.
      class LspRenameEdits < Tool
        define(
          name: "lsp_rename_edits",
          description: "Compute the rename edits for a declaration and its " \
                       "resolved references in an EXPRESS document. Address " \
                       "the declaration either by position (LSP 0-based " \
                       "line/character in UTF-16 units) or by symbol_path " \
                       "(the dotted declaration path reported by lsp_inventory, " \
                       "e.g. 'document.exp.demo.base'). new_name is the new " \
                       "identifier. Returns changes (uri => [{range, newText}]) " \
                       "and the flat edits list with byte_start/byte_length.",
          schema: {
            "type" => "object",
            "properties" => {
              "source" => { "type" => "string",
                            "description" => "EXPRESS source text (alternative to path)" },
              "path" => { "type" => "string",
                          "description" => "Path to an EXPRESS file (alternative to source)" },
              "position" => {
                "type" => "object",
                "properties" => {
                  "line" => { "type" => "integer" },
                  "character" => { "type" => "integer" },
                },
                "required" => %w[line character],
                "description" => "LSP position of the declaration or a reference (0-based)",
              },
              "symbol_path" => {
                "type" => "string",
                "description" => "Dotted declaration path from lsp_inventory (alternative to position)",
              },
              "new_name" => { "type" => "string",
                              "description" => "New identifier for the declaration" },
            },
            "anyOf" => [
              { "required" => ["source"] },
              { "required" => ["path"] },
            ],
            "required" => ["new_name"],
          },
        )

        private

        def perform(args)
          source, path = Inputs.source_and_path(args)
          new_name = args["new_name"]
          unless new_name.is_a?(String) && !new_name.empty?
            raise ToolError, "new_name must be a non-empty string"
          end

          if args["position"]
            rename_at_position(args["position"], source, path, new_name)
          elsif args["symbol_path"].is_a?(String)
            rename_at_symbol(source, args["symbol_path"], new_name)
          else
            raise ToolError, "provide position ({line, character}) or symbol_path"
          end
        end

        def rename_at_position(position, source, path, new_name)
          unless position.is_a?(Hash) && position["line"].is_a?(Integer) &&
              position["character"].is_a?(Integer)
            raise ToolError,
                  "position must be an object with integer line and character"
          end
          uri = "file://#{path}"
          workspace = Expressir::Lsp::Workspace.new
          workspace.open(uri: uri, text: source, path: path)
          changes = begin
            workspace.rename(uri, position, new_name)
          rescue StandardError => e
            raise ToolError, "rename failed: #{e.message}"
          end
          raise ToolError, "no declaration or reference at position #{position.inspect}" unless changes

          document = workspace.document(uri)
          edits = Array(changes["changes"][uri]).map do |edit|
            byte_range(document, edit["range"]).merge(
              "range" => edit["range"], "newText" => edit["newText"],
            )
          end
          { "changes" => changes["changes"], "edits" => edits, "uri" => uri }
        end

        def rename_at_symbol(source, symbol_path, new_name)
          rows = Expressir::Mcp::RenameEdits.rename_rows(source, symbol_path)
          raise ToolError, "no declaration at symbol_path #{symbol_path.inspect}" if rows.empty?

          document = Expressir::Lsp::Document.new(
            uri: "file://#{Expressir::Mcp::RenameEdits::INVENTORY_PATH}",
            text: source,
            path: Expressir::Mcp::RenameEdits::INVENTORY_PATH,
            parse: false,
          )

          edits = rows.map do |row|
            {
              "range" => document.range(row["sel_start"], row["sel_len"]),
              "newText" => new_name,
              "byte_start" => row["sel_start"],
              "byte_length" => row["sel_len"],
            }
          end
          verify_rename!(source, edits)
          changes = {
            document.uri => edits.map do |edit|
              { "range" => edit["range"], "newText" => edit["newText"] }
            end,
          }
          { "changes" => changes, "edits" => edits, "uri" => document.uri }
        end

        def byte_range(document, range)
          start_byte = byte_offset(document, range["start"])
          end_byte = byte_offset(document, range["end"])
          length = start_byte && end_byte ? end_byte - start_byte : nil
          { "byte_start" => start_byte, "byte_length" => length }
        end

        def byte_offset(document, position)
          document.byte_offset(position["line"], position["character"])
        end

        def verify_rename!(source, edits)
          text = source.b
          edits.sort_by { |edit| -edit["byte_start"] }.each do |edit|
            start = edit["byte_start"]
            length = edit["byte_length"]
            text = text.byteslice(0, start) + edit["newText"].b +
              text.byteslice(start + length, text.bytesize - start - length).to_s
          end
          text = text.force_encoding(source.encoding)
          # The native symbols engine parses the edited source and raises
          # on a syntax error without building the model or decoding the
          # symbol rows; the Ruby builder lane stays the fallback when
          # the extension lacks the bind.
          core = Expressir::Express::Core
          if core.bind?(:lsp_symbols)
            core.lsp_parse_source!(text)
          else
            Expressir::Express::Parser.from_exp(text)
          end
        rescue StandardError => e
          raise ToolError, "rename produced invalid EXPRESS: #{e.message}"
        end
      end
    end
  end
end
