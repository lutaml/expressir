# frozen_string_literal: true

module Expressir
  module Lsp
    # `textDocument/codeLens` and `codeLens/resolve`: one reference-count
    # lens per schema-level declaration. The lens carries `data` (uri and
    # declaration path); resolve counts the references across the open
    # documents and builds the show-references command.
    class CodeLens
      DECLARATION_COLLECTIONS = %i[
        entities types functions procedures rules constants
      ].freeze

      def initialize(workspace, document)
        @workspace = workspace
        @document = document
      end

      def result
        return [] unless @document.file

        declarations.filter_map do |node|
          next unless node.respond_to?(:id) && node.id

          {
            "range" => @document.range_for(node),
            "data" => { "uri" => @document.uri,
                        "path" => node.path.to_s,
                        "name" => node.id.to_s },
          }
        end
      end

      def resolve(lens)
        data = lens["data"]
        return lens unless data.is_a?(Hash)

        document = @workspace.document(data["uri"])
        node = document && find_declaration(document, data["path"])
        return lens unless node

        references = references_for(document, node)
        lens.merge(
          "command" => {
            "title" => reference_title(references.length),
            "command" => "expressir.showReferences",
            "arguments" => [document.uri,
                            document.range_for(node)["start"],
                            references],
          },
        )
      end

      private

      def declarations
        @document.schemas.flat_map do |schema|
          [
            schema,
            *DECLARATION_COLLECTIONS.flat_map { |collection| Array(schema.public_send(collection)) },
          ]
        end
      end

      def find_declaration(document, path)
        document.declaration_nodes.find do |node|
          node.respond_to?(:path) && node.path.to_s == path.to_s
        end
      end

      def references_for(document, node)
        position = document.range_for(node)["start"]
        @workspace.references(document.uri, position,
                              include_declaration: false)
      rescue StandardError
        []
      end

      def reference_title(count)
        count == 1 ? "1 reference" : "#{count} references"
      end
    end
  end
end
