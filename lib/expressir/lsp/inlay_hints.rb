# frozen_string_literal: true

module Expressir
  module Lsp
    # `textDocument/inlayHint`: parameter-name hints for calls whose
    # parameter names are not written at the call site — function and
    # procedure calls (declared or Annex B builtin) and entity
    # constructors. Call sites and argument starts are located lexically
    # over the masked text, so the hints do not depend on every
    # expression node carrying a source offset.
    class InlayHints
      KIND_PARAMETER = 2

      def initialize(workspace, document)
        @workspace = workspace
        @document = document
        @hints = {}
      end

      def result(range = nil)
        return [] unless @document.file
        return [] if @document.parse_error

        masked = CallSyntax.masked(@document)
        CallSyntax.scan_calls(masked).each do |call|
          next if range && !Ranges.within_position?(range, @document.position(call[:byte]))

          apply_call_hints(call, masked, range)
        end
        @hints.values.sort_by do |hint|
          [hint["position"]["line"], hint["position"]["character"]]
        end
      end

      private

      def apply_call_hints(call, masked, range)
        names = call_parameter_names(call)
        return if names.nil? || names.empty?

        offsets = CallSyntax.argument_starts(masked, call[:open])
        names.each_with_index do |name, index|
          add_hint(offsets[index], name, range) if offsets[index]
        end
      end

      def add_hint(byte, name, range)
        position = @document.position(byte)
        return if range && !Ranges.within_position?(range, position)
        return if @hints.key?(position)

        @hints[position] = {
          "position" => position,
          "label" => "#{name}:",
          "kind" => KIND_PARAMETER,
          "paddingRight" => true,
        }
      end

      def call_parameter_names(call)
        resolved = Callables.resolve(@workspace, @document, call[:name],
                                     call[:byte])
        if resolved
          return resolved_names(resolved)
        end

        Callables.builtin_parameters(call[:name])
      end

      def resolved_names(resolved)
        node = resolved[:node]
        return Callables.parameter_names(node) if procedure_or_function?(node)

        if node.is_a?(Model::Declarations::Entity)
          attributes = Callables.attributes_in_order(@workspace, node,
                                                     resolved[:doc] || @document)
          return attributes.filter_map do |attribute|
            attribute.respond_to?(:id) ? attribute.id : nil
          end
        end

        nil
      end

      def procedure_or_function?(node)
        node.is_a?(Model::Declarations::Function) ||
          node.is_a?(Model::Declarations::Procedure)
      end
    end
  end
end
