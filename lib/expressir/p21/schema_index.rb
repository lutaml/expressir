# frozen_string_literal: true

module Expressir
  module P21
    # Lookup and inheritance index over one schema's declaration inventory
    # (issue #1099). Part 21 validation resolves entity/type keywords,
    # mapped attribute slots and supertype closures for every instance;
    # walking `schema.entities`/`schema.types` per lookup and rescanning
    # the enclosing repository per closure step is
    # O(instances x entities). One index is built per validation pass (or
    # per {Typing}) and holds:
    #
    # * downcased entity and type tables (first declaration wins, matching
    #   the schema-order scan) and short-name aliases (ISO 10303-21
    #   clause 12.3),
    # * per-entity caches of the supertype closure, explicit attributes,
    #   own derived attributes and mapped Part 21 slots,
    # * per-attribute enumeration items/names,
    # * subtype constraints grouped by the entity they apply to.
    #
    # The index is a snapshot of the schema it was created for: callers
    # that mutate a schema create a fresh index (validation builds one per
    # run).
    class SchemaIndex
      EMPTY = [].freeze
      private_constant :EMPTY

      attr_reader :schema

      def initialize(schema, short_names: nil)
        @schema = schema
        @short_names = short_names.is_a?(Hash) ? short_names : nil
        @entity_map = nil
        @type_map = nil
        @entity_maps = {}.compare_by_identity
        @supertype_closures = {}.compare_by_identity
        @explicit_attributes = {}.compare_by_identity
        @own_derived_attributes = {}.compare_by_identity
        @mapped_slots = {}.compare_by_identity
        @enumeration_items = {}.compare_by_identity
        @enumeration_names = {}.compare_by_identity
        @constraints_by_target = nil
      end

      # Direct schema entity lookup by keyword (case-insensitive id).
      def find_entity(keyword)
        entity_map[keyword.downcase]
      end

      # Like {#find_entity}, falling back to a short-name alias mapping
      # (exchange structure keyword -> schema entity name).
      def resolve_entity(keyword)
        key = keyword.downcase
        entity_map[key] || resolve_short_name(key)
      end

      # Direct schema type lookup by keyword (case-insensitive id).
      def find_type(keyword)
        type_map[keyword.downcase]
      end

      def explicit_attributes(entity)
        @explicit_attributes[entity] ||= Array(entity.attributes)
          .select { |attr| attr.instance_of?(Model::Declarations::Attribute) }
          .freeze
      end

      def own_derived_attributes(entity)
        @own_derived_attributes[entity] ||= Array(entity.attributes)
          .select do |attr|
            attr.instance_of?(Model::Declarations::DerivedAttribute)
          end.freeze
      end

      # The entity's supertype closure, nearest supertype first, cycle
      # safe. Same traversal and resolution rules as
      # {Model::Declarations::Entity#supertype_closure} (including
      # cross-schema resolution through the enclosing repository), with
      # the enclosing schema inventory indexed once instead of rescanned
      # per closure step.
      def supertype_closure(entity)
        @supertype_closures[entity] ||= build_supertype_closure(entity)
      end

      # Part 21 mapped slots for the entity (ISO 10303-21 clause 12):
      # supertype explicit attributes first, then own explicit attributes;
      # an attribute redeclared as DERIVED in the entity keeps its inherited
      # slot and is flagged derived.
      def mapped_slots(entity)
        @mapped_slots[entity] ||= begin
          own_derived_keys = own_derived_attributes(entity)
            .filter_map { |attr| attr.id&.downcase }
          inherited = supertype_closure(entity).flat_map do |supertype|
            explicit_attributes(supertype)
          end
          (inherited.map do |attr|
            [attr, own_derived_keys.include?(attr.id&.downcase)].freeze
          end + explicit_attributes(entity).map do |attr|
            [attr, false].freeze
          end).freeze
        end
      end

      # Enumeration items of an attribute's type (inline or through a
      # named type declaration); nil when the attribute is not an
      # enumeration.
      def enumeration_items(attr)
        return @enumeration_items[attr] if @enumeration_items.key?(attr)

        type = attr&.type
        @enumeration_items[attr] =
          if type.is_a?(Model::DataTypes::Enumeration)
            Array(type.items)
          elsif type.is_a?(Model::References::SimpleReference)
            declaration = find_type(type.id.to_s)
            underlying = declaration&.underlying_type
            underlying.is_a?(Model::DataTypes::Enumeration) ? Array(underlying.items) : nil
          end
      end

      # Lookup table of downcased enumeration item ids for the attribute,
      # or nil when it is not an enumeration (empty table when the
      # enumeration has no items).
      def enumeration_names(attr)
        return @enumeration_names[attr] if @enumeration_names.key?(attr)

        items = enumeration_items(attr)
        @enumeration_names[attr] = items && items.each_with_object({}) do |item, names|
          name = item.id&.downcase
          names[name] = true if name
        end
      end

      # Subtype constraints whose `applies_to` names the entity, in schema
      # order.
      def subtype_constraints_for(entity)
        constraints_by_target.fetch(entity.id&.safe_downcase, EMPTY)
      end

      private

      def entity_map
        @entity_map ||= build_declaration_map(@schema&.entities)
      end

      def type_map
        @type_map ||= build_declaration_map(@schema&.types)
      end

      def build_declaration_map(declarations)
        map = {}
        Array(declarations).each do |declaration|
          key = declaration.id&.downcase
          map[key] = declaration if key && !map.key?(key)
        end
        map
      end

      def resolve_short_name(key)
        target = @short_names && @short_names[key]
        return nil unless target

        entity_map[target.downcase]
      end

      def build_supertype_closure(entity)
        closure = []
        visited = { entity.id&.safe_downcase => true }
        queue = Array(entity.subtype_of).map do |ref|
          ref.respond_to?(:id) ? ref.id : ref
        end
        while (name = queue.shift)
          key = name&.safe_downcase
          next if key.nil? || visited.key?(key)

          supertype = find_supertype(key, entity)
          next unless supertype

          visited[key] = true
          closure << supertype
          queue.concat(Array(supertype.subtype_of).map do |ref|
            ref.respond_to?(:id) ? ref.id : ref
          end)
        end
        closure.freeze
      end

      def find_supertype(key, entity)
        container = enclosing_container(entity)
        return nil unless container.respond_to?(:schemas)

        entity_map_for(container)[key]
      end

      def enclosing_container(entity)
        container = entity.parent
        container = container.parent while container &&
            !container.is_a?(Model::Repository) &&
            !container.is_a?(Model::ExpFile)
        container
      end

      # First entity per downcased id across the enclosing repository's
      # schemas in declaration order, mirroring the Entity scan.
      def entity_map_for(container)
        @entity_maps[container] ||= begin
          map = {}
          container.schemas.each do |foreign|
            next unless foreign.respond_to?(:entities)

            Array(foreign.entities).each do |candidate|
              key = candidate.id&.safe_downcase
              map[key] = candidate if key && !map.key?(key)
            end
          end
          map
        end
      end

      def constraints_by_target
        @constraints_by_target ||= begin
          map = Hash.new { |hash, key| hash[key] = [] }
          Array(@schema&.subtype_constraints).each do |constraint|
            map[constraint.applies_to&.id&.safe_downcase] << constraint
          end
          map.each_value(&:freeze)
          map
        end
      end
    end
  end
end
