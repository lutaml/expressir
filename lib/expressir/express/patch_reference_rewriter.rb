# frozen_string_literal: true

module Expressir
  module Express
    # Rewrites the references that must follow a declaration renamed by
    # {PatchSchema} (eengine's patched schemas share declaration objects,
    # so a RENAME updates every use of the renamed id).
    #
    # Resolution is scoped rather than a name sweep:
    #
    # * declaration positions (attribute/parameter/constant/variable
    #   types, aggregate base types, SELECT and ENUMERATION members,
    #   subtype/supertype constraints, RULE FOR lists, entity
    #   constructors, SELF\ group qualifiers, INVERSE FOR entity
    #   qualifiers, interface imports) resolve in the type/entity
    #   declaration namespace, so a value binding sharing the name does
    #   not shadow them;
    # * expression positions resolve lexically (nearest enclosing scope
    #   wins: entity attributes including inherited ones, function
    #   parameters and locals, QUERY/REPEAT/ALIAS variables, imported
    #   names), so a local identifier that shadows the declaration keeps
    #   its name;
    # * attribute names and enumeration members
    #   (AttributeReference#attribute), SELF, schema ids and the bare
    #   attribute name of an INVERSE FOR clause are never renamed;
    # * USE/REFERENCE imports of the renamed schema update the imported
    #   original name while keeping the clause's local alias.
    #
    # Names are collected before the declaration id changes and applied
    # in the deterministic model traversal order.
    class PatchReferenceRewriter
      ReferenceEdit = Struct.new(:node, :renamed, :member, keyword_init: true)

      DECLARATION_KINDS = [
        Model::Declarations::Type,
        Model::Declarations::Entity,
      ].freeze

      DECLARATION_SCOPE_KINDS = [
        Model::Declarations::Schema,
        Model::Declarations::Function,
        Model::Declarations::Procedure,
        Model::Declarations::Rule,
      ].freeze

      def initialize(schemas)
        @schemas = Array(schemas).compact.uniq(&:object_id)
        @declaration_tables = {}.compare_by_identity
        @entity_bindings = {}.compare_by_identity
        @explicit_alias_names = {}.compare_by_identity
      end

      # The SimpleReference edits whose written name resolves to
      # +declaration+: the id follows the rename unless the reference uses
      # an interface alias, which is kept (its base_path still follows).
      # Must be called before +declaration.id+ changes.
      def collect(declaration, target_schema)
        old_id = declaration.id
        @old_target_path = declaration.path
        edits = []
        @schemas.each do |schema|
          collect_schema_references(schema, declaration, edits)
          interface_references(schema, target_schema, old_id).each do |reference|
            edits << ReferenceEdit.new(node: reference, renamed: true, member: false)
          end
        end
        edits
      end

      # Applies +new_name+ to the edits collected by {#collect} and moves
      # their resolved base paths to the renamed declaration.
      def apply(edits, declaration, new_name)
        new_path = declaration.path
        edits.each do |edit|
          reference = edit.node
          reference.id = new_name if edit.renamed
          next unless reference.base_path && new_path

          reference.base_path = moved_base_path(reference.base_path,
                                                new_path, edit.member)
        end
      end

      private

      def collect_schema_references(schema, declaration, edits)
        ModelTraversal.each_node(schema, schema.id.to_s) do |node, _key|
          next unless node.is_a?(Model::References::SimpleReference)
          next unless rename_candidate?(node)

          target = resolve(node, node.id)
          next unless target

          resolved, aliased = target
          if resolved.equal?(declaration)
            edits << ReferenceEdit.new(node: node, renamed: !aliased, member: false)
          elsif !aliased && member_of_declaration?(resolved, declaration)
            edits << ReferenceEdit.new(node: node, renamed: false, member: true)
          end
        end
      end

      # An enumeration member or nested declaration owned by the renamed
      # declaration keeps its name while its resolved path follows.
      def member_of_declaration?(resolved, declaration)
        node = resolved
        while node
          return true if node.equal?(declaration)

          node = node.parent
        end
        false
      end

      def moved_base_path(base_path, new_path, member)
        old_path = @old_target_path
        return new_path unless member
        return base_path unless old_path &&
          base_path.downcase.start_with?("#{old_path.downcase}.")

        "#{new_path}#{base_path[old_path.length..]}"
      end

      # SimpleReferences playing identifier roles that are not a
      # declaration reference (attribute/enumeration member names, SELF,
      # interface schema ids and bare INVERSE FOR attribute names).
      def rename_candidate?(node)
        parent = node.parent
        return false unless parent

        case parent
        when Model::References::AttributeReference
          !parent.attribute.equal?(node)
        when Model::References::GroupReference
          !parent.ref.equal?(node)
        when Model::Declarations::Interface
          !parent.schema.equal?(node)
        when Model::Declarations::InterfaceItem,
             Model::Declarations::UniqueRule
          false
        when Model::Declarations::InverseAttribute
          !parent.expression.equal?(node)
        else
          true
        end
      end

      def resolve(node, id)
        return nil unless id

        if declaration_position?(node)
          lookup_declaration(node, id)
        else
          lookup_lexical(node, id)
        end
      end

      def declaration_position?(node)
        parent = node.parent
        return false unless parent

        case parent
        when Model::Declarations::Parameter,
             Model::Declarations::Variable,
             Model::Declarations::Constant,
             Model::Declarations::Attribute
          parent.type.equal?(node)
        when Model::Declarations::Function
          parent.return_type.equal?(node)
        when Model::Declarations::Type
          parent.underlying_type.equal?(node)
        when Model::DataTypes::Aggregate,
             Model::DataTypes::Set,
             Model::DataTypes::List,
             Model::DataTypes::Bag,
             Model::DataTypes::Array
          parent.base_type.equal?(node)
        when Model::DataTypes::Select
          parent.based_on.equal?(node) ||
            Array(parent.items).any? { |item| item.equal?(node) }
        when Model::DataTypes::Enumeration
          parent.based_on.equal?(node)
        when Model::Declarations::Entity
          Array(parent.subtype_of).any? { |item| item.equal?(node) } ||
            parent.supertype_expression.equal?(node)
        when Model::SupertypeExpressions::BinarySupertypeExpression,
             Model::SupertypeExpressions::OneofSupertypeExpression
          true
        when Model::Declarations::SubtypeConstraint
          parent.applies_to.equal?(node) ||
            Array(parent.total_over).any? { |item| item.equal?(node) } ||
            parent.supertype_expression.equal?(node)
        when Model::Declarations::Rule
          Array(parent.applies_to).any? { |item| item.equal?(node) }
        when Model::Expressions::EntityConstructor,
             Model::References::GroupReference
          parent.entity.equal?(node)
        when Model::References::AttributeReference
          parent.parent.is_a?(Model::Declarations::InverseAttribute) &&
            parent.ref.equal?(node)
        else
          false
        end
      end

      # Type/entity declaration namespace: own declarations shadow
      # interface imports; value bindings (attributes, parameters,
      # variables, QUERY variables) are not consulted.
      def lookup_declaration(node, id)
        key = id.safe_downcase
        scope = node.parent
        while scope
          if DECLARATION_SCOPE_KINDS.any? { |kind| scope.is_a?(kind) }
            entry = declaration_table(scope)[key]
            return entry if entry
          end

          scope = scope.parent
        end
        nil
      end

      def declaration_table(scope)
        @declaration_tables[scope] ||= build_declaration_table(scope)
      end

      def build_declaration_table(scope)
        table = {}
        import_interfaced_declarations(scope, table) if scope.is_a?(Model::Declarations::Schema)
        local_declarations(scope).each do |declaration|
          key = declaration.id&.safe_downcase
          table[key] = [declaration, false] if key
        end
        table
      end

      def import_interfaced_declarations(scope, table)
        aliases = explicit_alias_names(scope)
        Array(scope.children).each do |child|
          next unless child.is_a?(Model::Declarations::InterfacedItem)

          base = child.base_item
          next unless DECLARATION_KINDS.any? { |kind| base.is_a?(kind) }

          key = child.id&.safe_downcase
          next unless key

          aliased = aliases.key?(key) || !child.id.casecmp?(base.id.to_s)
          table[key] = [base, aliased]
        end
      end

      # Interface items written with an explicit AS alias keep the alias
      # even when it spells the same name as the imported original.
      def explicit_alias_names(schema)
        @explicit_alias_names[schema] ||= begin
          names = {}
          Array(schema.interfaces).each do |interface|
            Array(interface.items).each do |item|
              names[item.id.safe_downcase] = true if item.id
            end
          end
          names
        end
      end

      def local_declarations(scope)
        case scope
        when Model::Declarations::Schema,
             Model::Declarations::Function,
             Model::Declarations::Procedure,
             Model::Declarations::Rule
          [*Array(scope.types), *Array(scope.entities)]
        else
          []
        end
      end

      # Lexical value namespace: the nearest binding in the enclosing
      # scopes wins. Entity scopes include inherited attributes, which
      # shadow outer declarations even though they are not own children.
      def lookup_lexical(node, id)
        key = id.safe_downcase
        scope = node.parent
        while scope
          binding = lexical_binding(scope, key)
          return binding if binding

          scope = scope.parent
        end
        nil
      end

      def lexical_binding(scope, key)
        if scope.is_a?(Model::Declarations::Entity)
          entity_binding(scope, key)
        elsif scope.respond_to?(:children_by_id)
          hit = scope.children_by_id[key]
          lexical_entry(hit, scope, key) if hit
        end
      end

      def lexical_entry(node, scope, key)
        if node.is_a?(Model::Declarations::InterfacedItem)
          base = node.base_item
          base = base.base_item if base.is_a?(Model::Declarations::InterfacedItem)
          aliased = !node.id.to_s.casecmp?(base.id.to_s)
          aliased ||= scope.is_a?(Model::Declarations::Schema) &&
            explicit_alias_names(scope).key?(key)
          [base, aliased]
        else
          [node, false]
        end
      end

      def entity_binding(entity, key)
        binding = entity_binding_table(entity)[key]
        binding ? [binding, false] : nil
      end

      def entity_binding_table(entity)
        @entity_bindings[entity] ||= begin
          table = {}
          collect_attributes(entity, table)
          Array(entity.supertype_closure).each do |supertype|
            collect_attributes(supertype, table)
          end
          table
        end
      end

      def collect_attributes(entity, table)
        entity_attributes(entity).each do |attr|
          key = attr.id&.safe_downcase
          table[key] ||= attr if key
        end
      end

      def entity_attributes(entity)
        [
          *Array(entity.attributes),
          *Array(entity.derived_attributes),
          *Array(entity.inverse_attributes),
        ]
      end

      # USE/REFERENCE clauses importing from the renamed schema name the
      # imported item by its original id; the local alias (InterfaceItem#id)
      # is left untouched.
      def interface_references(schema, target_schema, old_id)
        return [] unless target_schema

        Array(schema.interfaces).flat_map do |interface|
          next [] unless interface_targets?(interface, target_schema)

          Array(interface.items).filter_map do |item|
            ref = item.ref
            next unless ref.is_a?(Model::References::SimpleReference)
            next unless ref.id&.casecmp?(old_id)

            ref
          end
        end
      end

      def interface_targets?(interface, target_schema)
        schema_ref = interface.schema
        schema_id = schema_ref.is_a?(String) ? schema_ref : schema_ref&.id
        schema_id && target_schema.id && schema_id.casecmp?(target_schema.id)
      end
    end
  end
end
