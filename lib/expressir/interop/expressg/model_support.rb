# frozen_string_literal: true

module Expressir
  module Interop
    module Expressg
      # Model-reading helpers shared by the EXPRESS-G emitters. The model
      # has two parse lanes (Ruby and native core) that park collection
      # members differently; every accessor here normalizes both layouts
      # and guards the uninitialized sentinel.
      module ModelSupport
        AGGREGATE_CLASSES = [
          Expressir::Model::DataTypes::List,
          Expressir::Model::DataTypes::Set,
          Expressir::Model::DataTypes::Bag,
          Expressir::Model::DataTypes::Array,
          Expressir::Model::DataTypes::Aggregate,
        ].freeze

        SIMPLE_TYPE_NAMES = {
          Expressir::Model::DataTypes::String => "STRING",
          Expressir::Model::DataTypes::Integer => "INTEGER",
          Expressir::Model::DataTypes::Real => "REAL",
          Expressir::Model::DataTypes::Boolean => "BOOLEAN",
          Expressir::Model::DataTypes::Logical => "LOGICAL",
          Expressir::Model::DataTypes::Binary => "BINARY",
          Expressir::Model::DataTypes::Number => "NUMBER",
          Expressir::Model::DataTypes::Generic => "GENERIC",
          Expressir::Model::DataTypes::GenericEntity => "GENERIC_ENTITY",
        }.freeze

        AGGREGATION_LETTERS = {
          Expressir::Model::DataTypes::List => "L",
          Expressir::Model::DataTypes::Set => "S",
          Expressir::Model::DataTypes::Bag => "B",
          Expressir::Model::DataTypes::Array => "A",
        }.freeze

        # Reopened model attributes read back as an uninitialized sentinel
        # rather than nil; everything goes through this guard.
        def read(value)
          return nil if value.nil?
          return nil if defined?(Lutaml::Model::Utils) &&
            Lutaml::Model::Utils.respond_to?(:uninitialized?) &&
            Lutaml::Model::Utils.uninitialized?(value)

          value
        end

        def entities(schema)
          Array(read(schema&.entities))
        end

        def types(schema)
          Array(read(schema&.types))
        end

        def subtype_constraints(schema)
          Array(read(schema&.subtype_constraints))
        end

        def interfaces(schema)
          Array(read(schema&.interfaces))
        end

        def rules(schema)
          Array(read(schema&.rules))
        end

        # Explicit, derived then inverse attributes, whichever parse lane
        # filled the collections.
        def entity_attributes(entity)
          raw = Array(read(entity.attributes))
          explicit = raw.select do |attribute|
            attribute.instance_of?(Expressir::Model::Declarations::Attribute)
          end
          explicit + derived_attributes(entity, raw) +
            inverse_attributes(entity, raw)
        end

        def derived_attributes(entity, raw = nil)
          own = Array(read(entity.derived_attributes))
          return own if own.any?

          Array(raw || read(entity.attributes))
            .grep(Expressir::Model::Declarations::DerivedAttribute)
        end

        def inverse_attributes(entity, raw = nil)
          own = Array(read(entity.inverse_attributes))
          return own if own.any?

          Array(raw || read(entity.attributes))
            .grep(Expressir::Model::Declarations::InverseAttribute)
        end

        def attribute_kind(attribute)
          kind = read(attribute.kind)
          return kind if kind

          case attribute
          when Expressir::Model::Declarations::DerivedAttribute
            Expressir::Model::Declarations::Attribute::DERIVED
          when Expressir::Model::Declarations::InverseAttribute
            Expressir::Model::Declarations::Attribute::INVERSE
          else
            Expressir::Model::Declarations::Attribute::EXPLICIT
          end
        end

        def simple_type_name(type)
          SIMPLE_TYPE_NAMES.each do |klass, name|
            return name if type.is_a?(klass)
          end
          nil
        end

        def aggregate?(type)
          AGGREGATE_CLASSES.any? { |klass| type.is_a?(klass) }
        end

        def unwrap_aggregate(type)
          node = read(type)
          node = read(node.base_type) while node && aggregate?(node)
          node
        end

        def aggregate_letter(type)
          AGGREGATION_LETTERS.each do |klass, letter|
            return letter if type.is_a?(klass)
          end
          nil
        end

        # The Annex D cardinality suffix following the role name:
        # `A/B/L/S[l:u]`, `*A[1:3]` when UNIQUE, and `[]` for AGGREGATE.
        def aggregate_suffix(type)
          node = read(type)
          return nil unless node && aggregate?(node)

          letter = aggregate_letter(node)
          unique = node.respond_to?(:unique) && read(node.unique)
          prefix = unique ? "*" : ""
          if letter.nil?
            return "#{prefix}[]"
          end

          bounds = bound_suffix(node)
          "#{prefix}#{letter}#{bounds}"
        end

        def bound_suffix(type)
          first = bound_text(read(type.bound1))
          second = bound_text(read(type.bound2))
          return "" if first.nil? && second.nil?

          "[#{first}:#{second}]"
        end

        def bound_text(bound)
          return nil if bound.nil?
          return read(bound.value).to_s if bound.respond_to?(:value) && read(bound.value)
          if bound.is_a?(Expressir::Model::References::SimpleReference)
            return read(bound.id)
          end
          if bound.respond_to?(:source) && read(bound.source)
            return read(bound.source).to_s
          end

          nil
        end

        # The (old entity, old attribute) pair a redeclared attribute's
        # `SELF\entity.attribute` names, or nil when not redeclared.
        def redeclaration(attribute)
          supertype = read(attribute.supertype_attribute)
          return nil unless supertype.is_a?(
            Expressir::Model::References::AttributeReference,
          )

          group = read(supertype.ref)
          old_entity = if group.is_a?(Expressir::Model::References::GroupReference)
                         reference_id(read(group.entity))
                       end
          {
            entity: old_entity,
            attribute: reference_id(read(supertype.attribute)),
          }
        end

        # The role name without prefixes: the new name, or `old > new`
        # when a redeclaration renamed the attribute.
        def attribute_name_text(attribute)
          new_name = read(attribute.id).to_s
          old_name = redeclaration(attribute)&.fetch(:attribute, nil)
          return new_name if old_name.nil? || old_name.casecmp?(new_name)

          "#{old_name} > #{new_name}"
        end

        def reference_id(reference)
          return nil if reference.nil?
          return reference if reference.is_a?(String)
          return read(reference.id) if reference.respond_to?(:id)

          nil
        end

        def base_path_parts(reference)
          path = read(reference.respond_to?(:base_path) ? reference.base_path : nil)
          return nil unless path.is_a?(String) && !path.empty?

          path.split(".").reject(&:empty?)
        end

        def interface_schema_id(interface)
          schema_ref = read(interface.schema)
          return schema_ref if schema_ref.is_a?(String)

          reference_id(schema_ref)
        end

        # The schema names an interface statement names in its USE/REFERENCE
        # item list (renamed items map alias => original).
        def interface_items(interface)
          Array(read(interface.items)).filter_map do |item|
            original = reference_id(read(item.ref))
            next unless original

            alias_name = read(item.id)
            alias_name = original if alias_name.nil? || alias_name.empty?
            { alias: alias_name, original: original }
          end
        end

        def rule_constrained_entity_ids(schema)
          ids = []
          rules(schema).each do |rule|
            Array(read(rule.applies_to)).each do |reference|
              id = reference_id(reference)
              ids << id.downcase if id
            end
            Array(read(rule.entities)).each do |entity|
              id = reference_id(entity)
              ids << id.downcase if id
            end
          end
          ids.uniq
        end

        def unique_constrained_attribute_ids(entity)
          Array(read(entity.unique_rules)).flat_map do |rule|
            Array(read(rule.attributes)).filter_map do |reference|
              attribute_reference_name(reference)
            end
          end.uniq
        end

        # The attribute name a UNIQUE rule item names: a bare attribute
        # reference or a qualified `SELF\entity.attribute` reference
        # (Annex D scls-d53 marks the constrained attribute with `*`).
        def attribute_reference_name(reference)
          node = read(reference)
          if node.is_a?(Expressir::Model::References::AttributeReference)
            return reference_id(read(node.attribute))&.downcase
          end

          reference_id(node)&.downcase
        end

        def where_constrained_attribute_ids(entity, attributes)
          names = attributes.filter_map do |attribute|
            read(attribute.id)&.downcase
          end
          return [] if names.empty?

          referenced = []
          seen = {}.compare_by_identity
          Array(read(entity.where_rules)).each do |rule|
            collect_simple_references(read(rule.expression), referenced, seen)
          end
          referenced.uniq & names
        end

        def collect_simple_references(node, result, seen)
          return if node.nil? || seen.key?(node)

          seen[node] = true
          if node.is_a?(Expressir::Model::ModelElement)
            if node.is_a?(Expressir::Model::References::SimpleReference)
              id = read(node.id)
              result << id.downcase if id
            end
            node.class.attributes.each_key do |name|
              value = begin
                node.public_send(name)
              rescue StandardError
                nil
              end
              Array(value).each do |child|
                collect_simple_references(child, result, seen) if child.is_a?(Expressir::Model::ModelElement)
              end
            end
          end
        end

        # Branch groups (`1` for ONEOF, `&` for AND) for a supertype's
        # logical structure, in expression order:
        # `{ marker: "1"|"&", members: [subtype_id, ...] }`.
        #
        # Derived from the supertype entity's own SUPERTYPE OF
        # expression and from each subtype constraint that applies to
        # it. ONEOF (`1`) and AND (`&`) are the only supertype
        # expressions EXPRESS-G can draw (ISO 10303-11 Annex D,
        # "Subtype/supertype"); ANDOR and other boolean forms carry no
        # marker, while any ONEOF/AND groups nested inside them are
        # still collected.
        def branch_groups(schema, supertype_entity)
          groups = []
          seen = {}.compare_by_identity
          walk_branch_groups(read(supertype_entity.supertype_expression),
                             groups, seen)
          subtype_constraints(schema).each do |constraint|
            applies_to = reference_id(read(constraint.applies_to))
            next unless applies_to&.casecmp?(supertype_entity.id.to_s)

            walk_branch_groups(read(constraint.supertype_expression),
                               groups, seen)
          end
          groups.reject { |group| group[:members].empty? }
        end

        def walk_branch_groups(expression, groups, seen)
          return if expression.nil? || seen.key?(expression)

          seen[expression] = true
          case expression
          when Expressir::Model::SupertypeExpressions::OneofSupertypeExpression
            members = []
            Array(read(expression.operands)).each do |operand|
              register_branch_operand(operand, members, groups, seen)
            end
            groups << { marker: "1", members: members.uniq } if members.any?
          when Expressir::Model::SupertypeExpressions::BinarySupertypeExpression
            if read(expression.operator) == "AND"
              members = []
              collect_and_members(expression, members, groups, seen, root: true)
              groups << { marker: "&", members: members.uniq } if members.any?
            else
              [read(expression.operand1), read(expression.operand2)].each do |operand|
                walk_nested_branch(operand, groups, seen)
              end
            end
          end
        end

        def register_branch_operand(operand, members, groups, seen)
          node = read(operand)
          if node.is_a?(Expressir::Model::References::SimpleReference)
            id = read(node.id)
            members << id.downcase if id
          elsif node.is_a?(Expressir::Model::ModelElement)
            walk_branch_groups(node, groups, seen)
          end
        end

        def walk_nested_branch(operand, groups, seen)
          node = read(operand)
          return unless node.is_a?(Expressir::Model::ModelElement)
          return if node.is_a?(Expressir::Model::References::SimpleReference)

          walk_branch_groups(node, groups, seen)
        end

        # Flattens a chain of AND operators into one branch group
        # (`a AND b AND c` parses as AND(AND(a, b), c)); a nested
        # ONEOF/ANDOR expression becomes its own group.
        def collect_and_members(expression, members, groups, seen, root: false)
          node = read(expression)
          return if node.nil?

          if node.is_a?(Expressir::Model::References::SimpleReference)
            id = read(node.id)
            members << id.downcase if id
          elsif node.is_a?(Expressir::Model::SupertypeExpressions::BinarySupertypeExpression) &&
              read(node.operator) == "AND"
            return if !root && seen.key?(node)

            seen[node] = true
            collect_and_members(read(node.operand1), members, groups, seen)
            collect_and_members(read(node.operand2), members, groups, seen)
          elsif node.is_a?(Expressir::Model::ModelElement)
            walk_branch_groups(node, groups, seen)
          end
        end
      end
    end
  end
end
