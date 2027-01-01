module Expressir
  module Express
    # @abstract
    class ModelVisitor
      def visit(node)
        # Descend only into attributes that can hold ModelElement children
        # (the per-class cached list, as the structural walkers use): every
        # other declared attribute is scalar/reference data whose reader
        # was dispatched and discarded per node. Visiting the same nodes in
        # the same declared-attribute order.
        cache = Model::ModelElement.traversal_attributes_cache
        attributes = cache[node.class]
        attributes ||= node.class.traversal_attributes(cache)
        attributes.each do |symbol|
          value = node.public_send(symbol)

          case value
          when Array
            value.each do |val|
              visit(val) if val.is_a?(Model::ModelElement)
            end
          when Model::ModelElement
            visit(value)
          end
        end
      end
    end
  end
end
