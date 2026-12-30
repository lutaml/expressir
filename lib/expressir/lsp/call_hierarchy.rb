# frozen_string_literal: true

module Expressir
  module Lsp
    # `textDocument/callHierarchy/prepare` and the incoming/outgoing call
    # queries: callable items are functions and procedures; call sites
    # are located lexically (`CallSyntax`) and resolved through the
    # enclosing scopes (`Callables`) so the ranges are exact on every
    # parse lane.
    class CallHierarchy
      FUNCTION_KIND = 12
      METHOD_KIND = 6

      def initialize(workspace)
        @workspace = workspace
      end

      def prepare(uri, position)
        target = @workspace.target_at(uri, position)
        return nil unless target && callable?(target[:node])

        item(target[:doc], target[:node])
      end

      def incoming(item)
        declaration = resolve_item(item)
        return [] unless declaration

        callers = {}
        @workspace.documents.each_value do |document|
          collect_incoming(document, declaration, callers)
        end
        callers.map do |_key, entry|
          { "from" => item(entry[:target][:doc], entry[:target][:node]),
            "fromRanges" => entry[:ranges].uniq }
        end
      end

      def outgoing(item)
        declaration = resolve_item(item)
        return [] unless declaration

        document = declaration[:doc]
        node = declaration[:node]
        return [] if document.parse_error

        start = node.source_offset.to_i
        finish = start + span_length(node)
        callees = {}
        CallSyntax.scan_calls(CallSyntax.masked(document)).each do |call|
          next unless call[:byte] >= start && call[:byte] < finish

          target = Callables.resolve(@workspace, document, call[:name],
                                     call[:byte])
          next unless target && callable?(target[:node])

          add_call(callees, target, call_range(document, call))
        end
        callees.map do |_key, entry|
          { "to" => item(entry[:target][:doc], entry[:target][:node]),
            "fromRanges" => entry[:ranges].uniq }
        end
      end

      private

      def collect_incoming(document, declaration, callers)
        return unless document.file
        return if document.parse_error

        CallSyntax.scan_calls(CallSyntax.masked(document)).each do |call|
          target = Callables.resolve(@workspace, document, call[:name],
                                     call[:byte])
          next unless target && callable?(target[:node])
          next unless same_declaration?(target[:node], declaration[:node])

          caller = enclosing_callable(document, call[:byte])
          next unless caller

          add_call(callers, { doc: document, node: caller },
                   call_range(document, call))
        end
      end

      def call_range(document, call)
        document.range(call[:byte], call[:name].bytesize)
      end

      def enclosing_callable(document, byte)
        document.enclosing_scopes(byte).find { |scope| callable?(scope) }
      end

      def callable?(node)
        node.is_a?(Model::Declarations::Function) ||
          node.is_a?(Model::Declarations::Procedure)
      end

      def same_declaration?(left, right)
        left.respond_to?(:path) && right.respond_to?(:path) &&
          left.path.to_s.casecmp?(right.path.to_s)
      end

      def add_call(calls, target, range)
        return unless target

        key = [target[:doc].uri, target[:node].path.to_s]
        entry = (calls[key] ||= { target: target, ranges: [] })
        entry[:ranges] << range
      end

      def resolve_item(item)
        return nil unless item.is_a?(Hash)

        data = item["data"]
        if data.is_a?(Hash) && data["uri"]
          document = @workspace.document(data["uri"])
          candidates = document&.declaration_nodes || []
          node = candidates.find do |candidate|
            candidate.respond_to?(:path) &&
              candidate.path.to_s == data["path"].to_s
          end
          return { doc: document, node: node } if node
        end

        position = item.dig("selectionRange", "start")
        position && @workspace.target_at(item["uri"], position)
      end

      def item(document, node)
        result = {
          "name" => node.id.to_s,
          "kind" => node.is_a?(Model::Declarations::Function) ? FUNCTION_KIND : METHOD_KIND,
          "uri" => document.uri,
          "range" => @workspace.node_range(document, node),
          "selectionRange" => document.range_for(node),
          "data" => { "uri" => document.uri, "path" => node.path.to_s },
        }
        detail = schema_id(node)
        result["detail"] = detail if detail
        result
      end

      def schema_id(node)
        current = node.parent
        current = current.parent while current && !schema?(current)
        current && current.id.to_s
      end

      def schema?(node)
        node.is_a?(Model::Declarations::Schema)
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
    end
  end
end
