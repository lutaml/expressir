# frozen_string_literal: true

module Expressir
  module Mcp
    # JSON <-> EXPRESS evaluator value conversion. Tool arguments use
    # plain JSON values with typed wrappers for the non-JSON EXPRESS
    # values: logicals as booleans or {"logical": "unknown"},
    # aggregates as arrays or {"kind": "set", "elements": [...]},
    # binaries as {"binary": "16"}, enumerations as
    # {"enumeration": {"type": ..., "item": ...}}.
    module Values
      V = Expressir::Eval::Values

      module_function

      def decode(value)
        case value
        when Integer, Float, String then value
        when true then V::Logical.true_value
        when false then V::Logical.false_value
        when Array
          V::Aggregate.of(:list, value.map { |item| decode(item) })
        when Hash then decode_hash(value)
        when nil then V::INDETERMINATE
        else
          raise ToolError, "unsupported argument value #{value.class}"
        end
      end

      def decode_hash(value)
        if value.key?("kind") && value.key?("elements")
          elements = Array(value["elements"]).map { |item| decode(item) }
          V::Aggregate.of(value["kind"].to_s.to_sym, elements)
        elsif value.key?("binary")
          V::Binary.new(bits: value["binary"].to_s)
        elsif value.key?("logical")
          decode_logical(value["logical"].to_s)
        elsif value.key?("enumeration")
          enumeration = value["enumeration"]
          unless enumeration.is_a?(Hash)
            raise ToolError,
                  "enumeration must be an object with type and item"
          end
          V::Enumeration.new(type: enumeration["type"], item: enumeration["item"])
        else
          raise ToolError,
                "unsupported argument object with keys: #{value.keys.join(', ')}"
        end
      end

      def decode_logical(text)
        case text.downcase
        when "true" then V::Logical.true_value
        when "false" then V::Logical.false_value
        when "unknown", "?" then V::Logical.unknown
        else raise ToolError, "unknown logical value #{text.inspect}"
        end
      end

      def encode(value)
        case value
        when V::Simple then encode(value.value)
        when V::Logical then value.to_s
        when V::Aggregate
          {
            "kind" => value.kind.to_s,
            "elements" => value.elements.map { |item| encode(item) },
          }
        when V::Binary then { "binary" => value.bits.to_s }
        when V::Enumeration
          {
            "enumeration" => {
              "type" => encode(value.type),
              "item" => value.item,
            },
          }
        when V::Instance then { "instance" => value.id.to_s }
        when Array then value.map { |item| encode(item) }
        when Hash then value.transform_values { |item| encode(item) }
        else
          value.equal?(V::INDETERMINATE) ? "?" : value
        end
      end
    end
  end
end
