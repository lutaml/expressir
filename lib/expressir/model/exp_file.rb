# frozen_string_literal: true

module Expressir
  module Model
    # Represents a single EXPRESS file containing schemas and preamble remarks.
    # This class preserves file-level information including:
    # - File path for reference
    # - Preamble remarks (comments at the top of the file before any schema)
    # - Schemas defined in this file
    #
    # A Repository contains multiple ExpFile instances when parsing multiple files,
    # or a single ExpFile when parsing a single file.
    class ExpFile < ModelElement
      include HasId
      include ScopeContainer

      collection_attributes :schemas

      attribute :path, :string
      attribute :schemas, Declarations::Schema, collection: true,
                                                initialize_empty: true
      attribute :_class, :string, default: -> { self.class.name }

      key_value do
        map "_class", to: :_class, render_default: true
        map "path", to: :path
        map "schemas", to: :schemas
        # Hydrate-only: the core lane attaches the file-level remarks
        # (the preamble and the tail after the last END_SCHEMA) to the
        # root node; the Ruby attacher sets them on the model directly.
        # They never serialize, exactly as on the Ruby-built model.
        map "untagged_remarks", to: :untagged_remarks, serialize: false
      end

      # The model-hash wire this file was hydrated from, retained by
      # the core parse lane (issue #22): the Rust formatter renders
      # THIS wire, whose nil-vs-empty collections are exactly as the
      # core emitted them (a `to_hash` round trip would drop empty
      # collections and lose paren-less-function semantics). Not a
      # lutaml attribute — it never serializes.
      attr_accessor :core_wire

      # Structural fingerprint of this file's model recorded when
      # +core_wire+ was retained (see #structural_stamp). The Checker
      # re-computes it before trusting the wire: attribute writers clear
      # +core_wire+ themselves (ModelElement#invalidate_retained_wire!),
      # and the stamp also catches in-place collection edits, which
      # never call a writer.
      attr_accessor :core_wire_stamp

      # Clears the retained parse wire: any later mutation of this
      # file's model means it no longer matches the wire
      # (ModelElement#record_mutation calls this up the parent chain).
      def invalidate_retained_wire!
        super
        self.core_wire = nil
        self.core_wire_stamp = nil
      end

      # A write on the ExpFile itself (path, schemas) lands here, not on
      # a child's parent walk.
      def record_mutation(attribute_name, value = nil)
        result = super
        invalidate_retained_wire!
        result
      end

      def record_mutation_collection(attribute_name, value)
        result = super
        invalidate_retained_wire!
        result
      end

      # A structural fingerprint of this file's model: each node's class,
      # id and collection arities in traversal order. Deterministic for
      # an unmodified model and cheap enough to recompute on demand
      # (linear over the tree, no allocations per node).
      def structural_stamp
        stamp = 0x811c9dc5
        mask = 0xFFFFFFFFFFFFFFFF
        cache = ModelElement.traversal_attributes_cache
        stack = [self]
        while (node = stack.pop)
          stamp = ((stamp ^ node.class.object_id) * 0x01000193) & mask
          id = stamp_identity(node)
          stamp = ((stamp ^ id.hash) * 0x01000193) & mask if id
          attributes = cache[node.class] ||
            node.class.traversal_attributes(cache)
          attributes.each do |attr|
            value = node.public_send(attr)
            case value
            when Array
              stamp = ((stamp ^ value.length) * 0x01000193) & mask
              index = value.length - 1
              while index >= 0
                item = value[index]
                stack << item if item.is_a?(ModelElement)
                index -= 1
              end
            when ModelElement
              stack << value
            end
          end
        end
        stamp
      end

      # Returns the file path as the identifier
      # @return [String, nil] The file path or nil
      def id
        path
      end

      # @return [Array<Declaration>]
      def children
        schemas
      end

      private

      def stamp_identity(node)
        return node.id if node.is_a?(HasId)
        return node.id if node.is_a?(References::SimpleReference)

        nil
      end
    end
  end
end
