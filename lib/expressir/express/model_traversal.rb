# frozen_string_literal: true

module Expressir
  module Express
    # Structural traversal over model trees, mirroring {ModelVisitor}:
    # every typed attribute, statements included. Nodes are keyed by
    # attribute path plus array index — stable across a compiled-set
    # round trip because the wire is byte-identical — which is what the
    # remark and reference overlays key on ({Model::ModelElement#path}
    # is empty for id-less nodes).
    module ModelTraversal
      module_function

      # Walks +node+'s subtree in declared-attribute order, yielding each
      # node with its structural key. With `wire_parents: true` the walk
      # also sets every node's parent pointer (the
      # {Model::ModelElement#wire_parents} contract) in the same pass, so
      # the warm compiled-set load wires parents and applies its sidecar
      # overlays in one walk instead of three (issue #985).
      def each_node(node, key, parent = nil, wire_parents: false,
                    attributes_cache: nil, &block)
        if wire_parents && node.is_a?(Model::ModelElement)
          node.parent = parent
        end
        yield node, key
        return unless node.is_a?(Model::ModelElement)

        attributes_cache ||= Model::ModelElement.traversal_attributes_cache
        node.class.traversal_attributes(attributes_cache).each do |attr|
          value = node.public_send(attr)
          case value
          when Array
            value.each_with_index do |item, index|
              next unless item.is_a?(Model::ModelElement)

              each_node(item, "#{key}/#{attr.name}[#{index}]", node,
                        wire_parents: wire_parents,
                        attributes_cache: attributes_cache, &block)
            end
          when Model::ModelElement
            each_node(value, "#{key}/#{attr.name}", node,
                      wire_parents: wire_parents,
                      attributes_cache: attributes_cache, &block)
          end
        end
      end

      def each_model(models, wire_parents: false, &block)
        attributes_cache = Model::ModelElement.traversal_attributes_cache
        models.each_with_index do |model, index|
          each_node(model, "model[#{index}]", nil,
                    wire_parents: wire_parents,
                    attributes_cache: attributes_cache, &block)
        end
      end
    end
  end
end
