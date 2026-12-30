# frozen_string_literal: true

module Expressir
  module Lsp
    # `textDocument/selectionRange`: for each requested position, the
    # nested selection chain from the identifier under the cursor through
    # every enclosing model node and its line to the whole document.
    class SelectionRanges
      def initialize(workspace, document)
        @workspace = workspace
        @document = document
      end

      def result(positions)
        Array(positions).map { |position| chain_at(position) }
      end

      private

      def chain_at(position)
        byte = @document.byte_offset(position["line"].to_i,
                                     position["character"].to_i)
        return selection_node([document_bounds]) unless byte && @document.file

        selection_node(nested_bounds(byte, position))
      end

      def nested_bounds(byte, position)
        candidates = model_bounds(byte) + [line_bounds(byte), document_bounds]
        token = token_bounds(position)
        candidates << token if token
        candidates = candidates.uniq.sort_by { |start, finish| finish - start }.reverse
        kept = []
        candidates.each do |bounds|
          kept << bounds if kept.empty? || contains_bounds?(kept.last, bounds)
        end
        kept
      end

      def model_bounds(byte)
        limit = @document.text.bytesize
        @document.all_nodes.filter_map do |node|
          start = node.respond_to?(:source_offset) ? node.source_offset : nil
          next unless start

          finish = [start + span_length(node), limit].min
          [start, finish] if byte.between?(start, finish)
        end
      end

      def span_length(node)
        length = node.respond_to?(:source_length) ? node.source_length.to_i : 0
        return length if length.positive?

        if node.respond_to?(:source) && node.source
          node.source.to_s.bytesize
        else
          0
        end
      end

      def token_bounds(position)
        token = @document.token_at(position)
        token && [token.start_byte, token.end_byte]
      end

      def line_bounds(byte)
        line = @document.position(byte)["line"]
        start = @document.byte_offset(line, 0)
        following = @document.byte_offset(line + 1, 0)
        finish = following ? following - 1 : @document.text.bytesize
        [start, [finish, start].max]
      end

      def document_bounds
        [0, @document.text.bytesize]
      end

      def contains_bounds?(outer, inner)
        outer[0] <= inner[0] && inner[1] <= outer[1]
      end

      def selection_node(bounds_list)
        nodes = bounds_list.map do |start, finish|
          { "range" => @document.range(start, finish - start) }
        end
        nodes.each_with_index do |node, index|
          node["parent"] = nodes[index - 1] if index.positive?
        end
        nodes.last
      end
    end
  end
end
