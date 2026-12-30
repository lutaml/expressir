# frozen_string_literal: true

module Expressir
  module Lsp
    # `textDocument/documentLink`: schema references in USE FROM /
    # REFERENCE FROM clauses (and their item references) link to the
    # open document defining them; URLs inside remarks link to the web.
    class DocumentLinks
      URL_PATTERN = %r{https?://[^\s*)\]\}>,;]+}
      COMMENT_KINDS = %i[line_comment block_comment].freeze

      def initialize(workspace, document)
        @workspace = workspace
        @document = document
      end

      def result
        (interface_links + comment_url_links)
          .sort_by { |link| [link["range"]["start"]["line"], link["range"]["start"]["character"]] }
      end

      private

      def interface_links
        @document.schemas.flat_map do |schema|
          Array(schema.interfaces).flat_map do |interface|
            [schema_interface_link(interface), *interface_item_links(interface)]
          end
        end.compact
      end

      def schema_interface_link(interface)
        reference = interface.schema
        return nil unless reference?(reference)

        target = @workspace.schema_by_id(reference.id)
        return nil unless target

        link(reference, target[:doc].uri, "Open schema #{reference.id}")
      end

      def interface_item_links(interface)
        target = @workspace.schema_by_id(interface.schema&.id)
        return [] unless target

        Array(interface.items).filter_map do |item|
          reference = item.ref
          next unless reference?(reference)
          next unless target[:schema].find(reference.id)

          link(reference, target[:doc].uri, "Open #{reference.id}")
        end
      end

      def reference?(reference)
        reference.is_a?(Model::References::SimpleReference) && reference.id
      end

      def link(reference, target_uri, tooltip)
        start = reference.source_offset
        return nil unless start

        length = reference.source_length.to_i
        length = reference.id.to_s.bytesize unless length.positive?
        {
          "range" => @document.range(start, length),
          "target" => target_uri,
          "tooltip" => tooltip,
        }
      end

      def comment_url_links
        SourceScanner.new(@document.text).spans.flat_map do |span|
          next [] unless COMMENT_KINDS.include?(span.kind)

          url_links_in(span)
        end
      end

      def url_links_in(span)
        span.text.to_enum(:scan, URL_PATTERN).map do
          match = Regexp.last_match
          url = match[0].sub(/[.,;:]+\z/, "")
          start = span.start_byte + match.pre_match.bytesize
          {
            "range" => @document.range(start, url.bytesize),
            "target" => url,
            "tooltip" => "Open #{url}",
          }
        end
      end
    end
  end
end
