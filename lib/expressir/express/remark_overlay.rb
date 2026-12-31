# frozen_string_literal: true

module Expressir
  module Express
    # Remarks are deterministic given the sources, so the batch path
    # persists them as an overlay next to the compiled-set artifact;
    # warm loads re-apply the overlay instead of re-running the
    # {RemarkAttacher}.
    #
    # Nodes are keyed structurally — attribute path plus array index —
    # because {Model::ModelElement#path} is empty for id-less nodes
    # (statements), and the wire is byte-identical between the cold
    # write and the warm apply, so structural keys match exactly.
    module RemarkOverlay
      CAPTURED = %w[remarks remark_items informal_propositions untagged_remarks header].freeze
      CAPTURED_LOOKUP = CAPTURED.to_h { |attr| [attr, true] }.freeze

      # Marks a JSON value the overlay hydrator does not recognize; the
      # entry falls back to the public setter's own cast.
      UNHYDRATED = Object.new.freeze

      class << self
        def write(set_path, models)
          overlay = {}
          ModelTraversal.each_model(models) do |node, key|
            entry = {}
            CAPTURED.each do |attr|
              next unless node.respond_to?(attr)

              value = node.public_send(attr)
              entry[attr] = value if attr == "header" ? value : value&.any?
            end
            overlay[key] = entry if entry.any?
          end
          return if overlay.empty?

          require "json"
          File.write("#{set_path}.remarks.json", JSON.generate(overlay))
        end

        # Parsed remarks sidecar for +set_path+, or nil when absent.
        def load(set_path)
          overlay_path = "#{set_path}.remarks.json"
          return nil unless File.exist?(overlay_path)

          require "json"
          JSON.parse(File.read(overlay_path))
        end

        # Recursively parent restored nodes and invalidate id-memos so
        # find()/resolve_path_in_scope sees them, exactly as the
        # RemarkAttacher's own bookkeeping does.
        def wire_overlay_value(parent, value, attributes_cache = nil)
          case value
          when Array
            value.each do |item|
              wire_overlay_value(parent, item, attributes_cache)
            end
          when Model::ModelElement
            parent_value = parent.is_a?(Model::ModelElement) ? parent : nil
            value.parent = parent_value if value.respond_to?(:parent=)
            if parent_value.respond_to?(:reset_children_by_id)
              parent_value.reset_children_by_id
            end
            attributes_cache ||=
              Model::ModelElement.traversal_attributes_cache
            value.class.traversal_attributes(attributes_cache).each do |attr|
              inner = value.public_send(attr)
              next unless inner.is_a?(Model::ModelElement) || inner.is_a?(Array)

              wire_overlay_value(value, inner, attributes_cache)
            end
          end
        end

        # Applies one node's overlay entry: restores each captured
        # attribute and wires the restored value's subtree.
        def apply_entry(node, entry)
          klass = node.class
          attributes = klass.attributes
          attributes_cache = nil
          entry.each do |attr_name, value|
            next if value.nil? || value == false
            next unless CAPTURED_LOOKUP[attr_name]

            definition = attributes[attr_name.to_sym]
            next unless definition

            setter = :"#{attr_name}="
            next unless node.respond_to?(setter)

            prepared, typed, wire = prepare_entry_value(definition, value)
            writer = setter
            if typed
              parsed = :"__assign_parsed_#{attr_name}="
              writer = parsed if klass.public_method_defined?(parsed)
            end
            node.public_send(writer, prepared)
            next unless wire

            # The writer casts JSON hashes into model objects; wire the
            # restored collection (the attacher parents every created
            # node and resets the child-id memo — reference resolution
            # relies on both).
            attributes_cache ||= Model::ModelElement.traversal_attributes_cache
            wire_overlay_value(node, node.public_send(attr_name),
                               attributes_cache)
          end
        end

        def apply(set_path, models)
          overlay = load(set_path)
          return unless overlay

          ModelTraversal.each_model(models) do |node, key|
            entry = overlay[key]
            apply_entry(node, entry) if entry
          end
        end

        private

        def serializable_type?(type)
          type.is_a?(Class) && type <= Lutaml::Model::Serializable
        end

        def string_type?(type)
          type == :string ||
            (defined?(Lutaml::Model::Type::String) &&
             type == Lutaml::Model::Type::String)
        end

        # Prepares one overlay value for its declared attribute: nested
        # model hashes are built through the class's +instantiate+
        # instead of the public setter's generic cast (which walks every
        # declared attribute and runs the parent-wiring constructor).
        # Returns the prepared value, whether it is already in the
        # attribute's stored shape (the compiled parsed writer can then
        # store it without re-casting), and whether its updated value
        # needs parent wiring. Anything the hydrator does not recognize
        # is passed through to the public setter's cast unchanged.
        def prepare_entry_value(definition, value)
          type = definition.unresolved_type
          if serializable_type?(type)
            converted = hydrate_attribute_value(type, definition.collection?,
                                                value)
            if converted.equal?(UNHYDRATED)
              return [value, false, type <= Model::ModelElement]
            end

            needs_cast = if definition.collection?
                           converted.any?(Hash)
                         else
                           converted.is_a?(Hash)
                         end
            [converted, !needs_cast, type <= Model::ModelElement]
          elsif string_type?(type)
            typed = if definition.collection?
                      value.is_a?(Array) && value.all?(String)
                    else
                      value.is_a?(String)
                    end
            [value, typed, false]
          else
            [value, false, false]
          end
        end

        def hydrate_attribute_value(type, collection, raw)
          if collection
            return raw if raw.nil?
            return UNHYDRATED unless raw.is_a?(Array)

            raw.map do |item|
              next item unless item.is_a?(Hash)

              converted = hydrate_model(type, item)
              return UNHYDRATED if converted.equal?(UNHYDRATED)

              converted
            end
          elsif raw.is_a?(Hash)
            hydrate_model(type, raw)
          else
            raw
          end
        end

        # Builds a model instance from a JSON overlay hash through the
        # class's +instantiate+ (the same bottom-up hydration the
        # compiled-set loader uses), converting nested model values
        # first. A hash naming a different _class than the declared type
        # or carrying an undeclared key returns UNHYDRATED so the caller
        # keeps the public setter's cast.
        def hydrate_model(type, hash)
          class_name = hash["_class"] || hash[:_class]
          return UNHYDRATED if class_name && class_name != type.name

          type_attributes = type.attributes
          attrs = {}
          hash.each do |key, raw|
            name = key.is_a?(String) ? key.to_sym : key
            definition = type_attributes[name]
            return UNHYDRATED unless definition

            converted = hydrate_declared_value(definition, raw)
            return UNHYDRATED if converted.equal?(UNHYDRATED)

            attrs[name] = converted
          end
          type.instantiate(attrs)
        rescue StandardError
          UNHYDRATED
        end

        def hydrate_declared_value(definition, raw)
          type = definition&.unresolved_type
          return raw unless serializable_type?(type)

          hydrate_attribute_value(type, definition.collection?, raw)
        end
      end
    end
  end
end
