# frozen_string_literal: true

module Expressir
  module Express
    # Shared model-tree helpers for the short-form <-> long-form
    # conversion and equivalence surfaces: detached deep copy,
    # attribute-driven traversal, and scope-aware reference rewriting.
    module ModelOps
      module_function

      # Attributes excluded from structural traversal. `_class` and
      # `source` are bookkeeping; `parent` walks back up the tree.
      SKIP_ATTRIBUTES = (Model::ModelElement::SKIP_ATTRIBUTES + [:parent]).freeze

      # SHTOLO's attribute-driven traversal: yields every ModelElement
      # reachable through the declared attributes.
      def each_node(root, &)
        stack = [root]
        until stack.empty?
          node = stack.pop
          yield(node)
          next unless node.is_a?(Model::ModelElement)

          traverse_children(node) { |child| stack.push(child) }
        end
      end

      # Yields the ModelElement children of `node`. Order follows the
      # declaration order of the class attributes; array children keep
      # their collection order.
      def traverse_children(node)
        node.class.attributes.each_key do |attr|
          next if SKIP_ATTRIBUTES.include?(attr)

          value = node.public_send(attr)
          case value
          when Array, Lutaml::Model::Collection
            value.each { |item| yield item if item.is_a?(Model::ModelElement) }
          when Model::ModelElement
            yield value
          end
        end
      end

      # Deep copy of a model subtree detached from its parent chain.
      # Marshal preserves every declared attribute (including tagged and
      # tail remarks); severing the parent links stops the dump from
      # dragging the whole repository along.
      def deep_copy(obj)
        sever = []
        node = obj
        while node.parent
          sever << node
          node = node.parent
        end
        saved = sever.map(&:parent)
        sever.each { |item| item.parent = nil }
        Marshal.load(Marshal.dump(obj))
      ensure
        sever.each_with_index { |item, index| item.parent = saved[index] }
      end

      # The identifier a reference-like value names: SimpleReference,
      # String or any HasId model element. Returns nil otherwise.
      def ref_id(ref)
        case ref
        when Model::References::SimpleReference then ref.id
        when Model::References::GroupReference then ref.entity&.id
        when String then ref
        when Model::ModelElement
          ref.is_a?(Model::HasId) ? ref.id : nil
        end
      end

      # The entity qualifier of an AttributeReference (`SELF\base.x`),
      # or nil when the reference is not qualified.
      def attribute_reference_entity(ref)
        return nil unless ref.is_a?(Model::References::AttributeReference)

        group = ref.ref
        if group.is_a?(Model::References::GroupReference)
          group.entity&.id
        end
      end

      # Rewrites declaration references inside one declaration subtree.
      #
      # `reference` is called with every SimpleReference id that is not
      # shadowed by a local binder (function/procedure parameters and
      # locals, query variables, alias and repeat loop variables, nested
      # declarations); it returns the replacement id or nil to keep the
      # original.
      # `string` is called with every string literal value and returns
      # the replacement or nil to keep the original.
      def rewrite_references!(node, reference: nil, string: nil)
        visit_references(node, {}, reference, string)
        node
      end

      def visit_references(node, bound, reference, string)
        case node
        when Array, Lutaml::Model::Collection
          node.each do |item|
            visit_references(item, bound, reference, string) if item.is_a?(Model::ModelElement)
          end
          return
        when Model::References::SimpleReference
          if reference && node.id && !bound.key?(node.id.safe_downcase)
            replaced = reference.call(node.id)
            node.id = replaced if replaced
          end
          return
        when Model::Literals::String
          if string && node.value
            replaced = string.call(node.value)
            node.value = replaced if replaced
          end
          return
        when Model::Expressions::QueryExpression
          visit_references(node.aggregate_source, bound, reference, string)
          inner = bind_name(bound, node.id)
          visit_references(node.expression, inner, reference, string)
          return
        when Model::Statements::Alias
          visit_references(node.expression, bound, reference, string)
          inner = bind_name(bound, node.id)
          visit_references(node.statements, inner, reference, string)
          return
        when Model::Statements::Repeat
          %i[bound1 bound2 increment while_expression
             until_expression].each do |attr|
            visit_references(node.public_send(attr), bound, reference, string)
          end
          inner = bind_name(bound, node.id)
          visit_references(node.statements, inner, reference, string)
          return
        when Model::Declarations::Function, Model::Declarations::Procedure,
             Model::Declarations::Rule
          inner = bind_scope_locals(node, bound)
          visit_children(node, inner, reference, string)
          return
        end
        return unless node.is_a?(Model::ModelElement)

        visit_children(node, bound, reference, string)
      end

      def visit_children(node, bound, reference, string)
        node.class.attributes.each_key do |attr|
          next if SKIP_ATTRIBUTES.include?(attr)

          value = node.public_send(attr)
          case value
          when Array, Lutaml::Model::Collection
            value.each do |item|
              visit_references(item, bound, reference, string) if item.is_a?(Model::ModelElement)
            end
          when Model::ModelElement
            visit_references(value, bound, reference, string)
          end
        end
      end

      def bind_name(bound, name)
        return bound if name.nil? || name.empty?

        bound.merge(name.safe_downcase => true)
      end

      # Local names visible inside a function/procedure/rule scope:
      # parameters, variables and nested declarations.
      def bind_scope_locals(node, bound)
        inner = bound.dup
        if node.is_a?(Model::Declarations::Function) ||
            node.is_a?(Model::Declarations::Procedure)
          Array(node.parameters).each do |param|
            inner[param.id.safe_downcase] = true if param.id
          end
        end
        Array(node.variables).each do |var|
          inner[var.id.safe_downcase] = true if var.id
        end
        %i[types entities constants functions procedures
           subtype_constraints].each do |collection|
          Array(node.public_send(collection)).each do |decl|
            inner[decl.id.safe_downcase] = true
          end
        end
        inner
      end

      # Replaces `node` by `replacement` in its parent's attribute slot.
      # Mirrors Shtolo's GenericEntity -> Generic conversion.
      def replace_in_parent(node, replacement)
        parent = node.parent
        return unless parent

        parent.class.attributes.each_key do |attr|
          next if SKIP_ATTRIBUTES.include?(attr)

          value = parent.public_send(attr)
          case value
          when Array, Lutaml::Model::Collection
            value.each_with_index do |item, index|
              value[index] = replacement if item.equal?(node)
            end
          else
            parent.public_send(:"#{attr}=", replacement) if value.equal?(node)
          end
        end
      end
    end
  end
end
