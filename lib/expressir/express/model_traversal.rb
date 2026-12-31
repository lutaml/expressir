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
      # Frozen index strings for the structural key of array children
      # (shared across walks; larger indices fall back to Integer#to_s).
      INDEX_NAMES = (0..127).map { |i| i.to_s.freeze }.freeze

      module_function

      # Walks +node+'s subtree in declared-attribute order, yielding each
      # node with its structural key. With `wire_parents: true` the walk
      # also sets every node's parent pointer (the
      # {Model::ModelElement#wire_parents} contract) in the same pass, so
      # the warm compiled-set load wires parents and applies its sidecar
      # overlays in one walk instead of three (issue #985).
      def each_node(node, key, parent = nil, wire_parents: false,
                    attributes_cache: nil, &block)
        if node.is_a?(Model::ModelElement)
          each_node_walk(node, key, parent, wire_parents, attributes_cache,
                         &block)
        else
          yield node, key
        end
      end

      def each_node_walk(node, key, parent, wire_parents, attributes_cache,
                         &block)
        node.parent = parent if wire_parents
        yield node, key
        cache = attributes_cache ||=
          Model::ModelElement.traversal_attributes_cache
        attributes = cache[node.class]
        attributes ||= node.class.traversal_attributes(cache)
        attributes.each do |attr|
          value = node.public_send(attr)
          case value
          when Array
            next if value.empty?

            prefix = "#{key}/#{attr.name}"
            value.each_with_index do |item, index|
              next unless item.is_a?(Model::ModelElement)

              index_name = INDEX_NAMES[index] || index.to_s
              each_node_walk(item, "#{prefix}[#{index_name}]", node,
                             wire_parents, cache, &block)
            end
          when Model::ModelElement
            each_node_walk(value, "#{key}/#{attr.name}", node,
                           wire_parents, cache, &block)
          end
        end
      end

      def each_model(models, wire_parents: false, &block)
        attributes_cache = Model::ModelElement.traversal_attributes_cache
        models.each_with_index do |model, index|
          key = "model[#{index}]"
          if model.is_a?(Model::ModelElement)
            each_node_walk(model, key, nil, wire_parents, attributes_cache,
                           &block)
          else
            yield model, key
          end
        end
      end
    end
  end
end
