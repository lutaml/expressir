# frozen_string_literal: true

module Expressir
  module Lsp
    # `textDocument/signatureHelp`: resolves the call enclosing the
    # cursor (function, procedure, entity constructor or Annex B
    # builtin) and reports its signature with the active parameter.
    class SignatureHelp
      def initialize(workspace, document)
        @workspace = workspace
        @document = document
      end

      def at(position)
        byte = @document.byte_offset(position["line"].to_i,
                                     position["character"].to_i)
        return nil unless byte

        call = call_at(byte)
        return nil unless call

        signature = signature_for(call)
        return nil unless signature

        active = call[:active]
        active = signature["parameters"].length - 1 if active >= signature["parameters"].length
        active = 0 if active.negative?
        {
          "signatures" => [signature],
          "activeSignature" => 0,
          "activeParameter" => active,
        }
      end

      private

      def call_at(byte)
        masked = masked_text
        open = CallSyntax.opening_paren_before(masked, byte)
        return nil unless open

        callee = CallSyntax.callee_before(masked, open)
        return nil unless callee

        { name: callee[:text], byte: callee[:byte],
          active: active_parameter(masked, open, byte) }
      end

      def active_parameter(masked, open, byte)
        depth = 0
        commas = 0
        index = open + 1
        while index < byte
          case masked.getbyte(index)
          when 40, 91 then depth += 1
          when 41, 93 then depth -= 1 if depth.positive?
          when 44 then commas += 1 if depth.zero?
          end
          index += 1
        end
        commas
      end

      def masked_text
        @masked_text ||= CallSyntax.masked(@document)
      end

      def signature_for(call)
        resolved = Callables.resolve(@workspace, @document, call[:name],
                                     call[:byte])
        if resolved
          node = resolved[:node]
          return declaration_signature(node, resolved[:doc] || @document) if callable?(node)

          return nil
        end

        builtin_signature(call[:name])
      end

      def callable?(node)
        node.is_a?(Model::Declarations::Function) ||
          node.is_a?(Model::Declarations::Procedure) ||
          node.is_a?(Model::Declarations::Entity)
      end

      def declaration_signature(node, document)
        labels = parameter_labels(node, document)
        label = if node.is_a?(Model::Declarations::Function)
                  "#{node.id}(#{labels.join('; ')}) : #{type_label(node.return_type)}"
                else
                  "#{node.id}(#{labels.join('; ')})"
                end
        {
          "label" => label,
          "parameters" => labels.map { |entry| { "label" => entry } },
        }
      end

      def parameter_labels(node, document)
        if node.is_a?(Model::Declarations::Entity)
          attributes = Callables.attributes_in_order(@workspace, node, document)
          return attributes.map { |attribute| parameter_label(attribute) }
        end

        Array(node.parameters).map { |parameter| parameter_label(parameter) }
      end

      def parameter_label(parameter)
        "#{parameter.id} : #{type_label(parameter.type)}"
      end

      def builtin_signature(name)
        names = Callables.builtin_parameters(name)
        return nil unless names

        label = "#{name.upcase}(#{names.join(', ')})"
        {
          "label" => label,
          "parameters" => names.map { |entry| { "label" => entry } },
        }
      end

      def type_label(node)
        return "GENERIC" if node.nil?
        return node.id.to_s if node.respond_to?(:id) && node.id

        text = node.respond_to?(:source) ? node.source.to_s.strip : ""
        return text unless text.empty?

        name = node.class.name.to_s.split("::").last.to_s
        name.match?(/\A[A-Za-z]+\z/) ? name.upcase : name
      end
    end
  end
end
