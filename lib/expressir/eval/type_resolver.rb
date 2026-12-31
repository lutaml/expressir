# frozen_string_literal: true

module Expressir
  module Eval
    # Resolves named declarations through a schema's USE / REFERENCE
    # interface graph (ISO 10303-11 clause 11) for the evaluator.
    #
    # Names are resolved the way the standard defines visibility:
    # local declarations shadow interfaces, USE FROM exposes entity and
    # defined data types (and, with no item list, every named type
    # declared in or use'd by the foreign schema), REFERENCE FROM
    # exposes constants, entities, functions, procedures and types, and
    # USE interfaces chain while REFERENCE interfaces do not (11.1-11.3).
    #
    # Besides the resolved declaration, every lookup carries the
    # qualified names the declaration is known by along the interface
    # chain: the local name in the current schema first, then each
    # interfaced schema's name down to the declaring schema (the
    # 'ANOTHER_SCHEMA.HISLIST' + 'THIS_SCHEMA.MYLIST' duplication of
    # the 15.25 example, and the role names of 15.20).
    class TypeResolver
      # declaration: the resolved Model::Declarations element.
      # names: qualified names in scope order (current schema first).
      Resolved = Struct.new(:declaration, :names, keyword_init: true)

      USE_ITEM_KINDS = [
        Model::Declarations::Entity,
        Model::Declarations::Type,
      ].freeze

      REFERENCE_ITEM_KINDS = [
        Model::Declarations::Constant,
        Model::Declarations::Entity,
        Model::Declarations::Function,
        Model::Declarations::Procedure,
        Model::Declarations::Type,
      ].freeze

      attr_reader :schema

      # The schema a declaration belongs to, through the model's parent
      # links (nil when the node is detached).
      def self.schema_of(node)
        current = node
        while current
          return current if current.is_a?(Model::Declarations::Schema)

          current = current.is_a?(Model::ModelElement) ? current.parent : nil
        end
        nil
      end

      # A foreign schema visible from +schema+ through its enclosing
      # file or repository (the same walk Schema#foreign_schema uses).
      def self.foreign_schema(schema, name)
        return nil if name.nil? || schema.nil?

        key = name.to_s.safe_downcase
        current = schema.parent
        while current
          if current.respond_to?(:children_by_id)
            found = current.children_by_id[key]
            return found if found.is_a?(Model::Declarations::Schema)
          end
          if current.respond_to?(:schemas)
            found = Array(current.schemas).find do |candidate|
              candidate.id&.safe_downcase == key
            end
            return found if found
          end
          current = current.is_a?(Model::ModelElement) ? current.parent : nil
        end
        nil
      end

      def initialize(schema)
        @schema = schema
        @scope_names = {}.compare_by_identity
        @names_cache = {}.compare_by_identity
      end

      # Resolves +name+ in the current schema's full scope: local
      # declarations, USE and REFERENCE interfaces (clauses 10, 11).
      def resolve(name)
        lookup(@schema, name, {}.compare_by_identity, used_only: false)
      end

      def entity(name)
        resolved = resolve(name)
        return resolved if resolved&.declaration.is_a?(Model::Declarations::Entity)

        nil
      end

      def type(name)
        resolved = resolve(name)
        return resolved if resolved&.declaration.is_a?(Model::Declarations::Type)

        nil
      end

      def function(name)
        resolved = resolve(name)
        return resolved if resolved&.declaration.is_a?(Model::Declarations::Function)

        nil
      end

      def procedure(name)
        resolved = resolve(name)
        return resolved if resolved&.declaration.is_a?(Model::Declarations::Procedure)

        nil
      end

      # Every qualified name by which +declaration+ is visible in the
      # current schema: its local name and the chain of interfaced
      # schema names when imported, or its declaring-schema qualified
      # name when it is only an implicit interface (11.4).
      def names_for(declaration)
        return [] unless declaration

        @names_cache[declaration] ||= compute_names_for(declaration)
      end

      # The named type declarations visible in the current schema
      # (local plus USE / REFERENCE interfaced), one Resolved per
      # declaration.
      def visible_types
        return [] unless @schema

        @visible_types ||= visible_scope_names(@schema).filter_map do |name|
          resolved = resolve(name)
          next unless resolved&.declaration.is_a?(Model::Declarations::Type)

          resolved
        end.uniq(&:declaration)
      end

      # The current schema plus every schema reachable through its
      # interfaces — the type extension context of 8.4.1 / 8.4.2.
      def visible_schemas
        return [] unless @schema

        @visible_schemas ||= begin
          result = []
          seen = {}.compare_by_identity
          queue = [@schema]
          until queue.empty?
            current = queue.shift
            next if seen[current]

            seen[current] = true
            result << current
            Array(current.interfaces).each do |interface|
              foreign = self.class.foreign_schema(current,
                                                  interface.schema&.id)
              queue << foreign if foreign && !seen[foreign]
            end
          end
          result
        end
      end

      private

      def compute_names_for(declaration)
        if declaration.id
          local = find_local(@schema, declaration.id)
          return [qualify(@schema, declaration.id)] if local.equal?(declaration)
        end

        Array(@schema.interfaces).each do |interface|
          names = names_via_interface(interface, declaration)
          return names if names
        end

        owner = self.class.schema_of(declaration)
        [owner&.id ? qualify(owner, declaration.id) : declaration.id.to_s.upcase]
      end

      def names_via_interface(interface, declaration)
        foreign = self.class.foreign_schema(@schema, interface.schema&.id)
        return nil unless foreign

        items = Array(interface.items)
        if items.empty?
          return nil unless interface.kind == Model::Declarations::Interface::USE

          visible_scope_names(foreign, used_only: true).each do |name|
            inner = lookup(foreign, name, {}, used_only: true)
            next unless inner&.declaration.equal?(declaration)
            next unless usable_kind?(interface.kind, inner.declaration)

            return [qualify(@schema, name)] + inner.names
          end
          return nil
        end

        items.each do |item|
          local_name = item_local_name(item)
          next unless local_name

          inner = lookup(foreign, item.ref&.id, {}, used_only: true)
          next unless inner&.declaration.equal?(declaration)
          next unless usable_kind?(interface.kind, inner.declaration)

          return [qualify(@schema, local_name)] + inner.names
        end
        nil
      end

      # Resolves +name+ in +schema+: local declarations first, then
      # interfaces. With used_only, only USE interfaces chain (11.3:
      # reference'd items are not local and cannot be chained).
      def lookup(schema, name, seen, used_only: false)
        return nil if name.nil? || schema.nil?

        key = name.to_s.safe_downcase
        return nil if Array(seen[schema]).include?(key)

        inner_seen = seen.merge(schema => Array(seen[schema]) + [key])
        declaration = find_local(schema, key)
        if declaration
          return Resolved.new(declaration: declaration,
                              names: [qualify(schema, declaration.id)])
        end

        Array(schema.interfaces).each do |interface|
          next if used_only && interface.kind != Model::Declarations::Interface::USE

          resolved = lookup_via_interface(schema, interface, key, inner_seen)
          return resolved if resolved
        end
        nil
      end

      def lookup_via_interface(schema, interface, key, seen)
        foreign = self.class.foreign_schema(schema, interface.schema&.id)
        return nil unless foreign

        items = Array(interface.items)
        if items.empty?
          inner = lookup(foreign, key, seen, used_only: true)
          return nil unless inner
          return nil unless usable_kind?(interface.kind, inner.declaration)

          return Resolved.new(
            declaration: inner.declaration,
            names: [qualify(schema, key)] + inner.names,
          )
        end

        item = items.find do |candidate|
          local = item_local_name(candidate)
          local && local.safe_downcase == key
        end
        return nil unless item

        inner = lookup(foreign, item.ref&.id, seen, used_only: true)
        return nil unless inner
        return nil unless usable_kind?(interface.kind, inner.declaration)

        Resolved.new(
          declaration: inner.declaration,
          names: [qualify(schema, item_local_name(item))] + inner.names,
        )
      end

      # Names visible in +schema+: its own declarations plus the names
      # its interfaces export. With used_only, only USE interfaces
      # contribute (what a foreign schema exposes for chaining).
      def visible_scope_names(schema, used_only: false, visited: nil)
        cache = @scope_names[schema] ||= {}
        cache_key = used_only ? :used : :all
        return cache[cache_key] if cache.key?(cache_key)

        visited ||= {}.compare_by_identity
        return [] if visited[schema]

        guard = visited.merge(schema => true)
        names = local_names(schema)
        Array(schema.interfaces).each do |interface|
          next if used_only && interface.kind != Model::Declarations::Interface::USE

          foreign = self.class.foreign_schema(schema, interface.schema&.id)
          next unless foreign
          next if guard[foreign]

          items = Array(interface.items)
          exported = if items.empty?
                       visible_scope_names(foreign, used_only: true, visited: guard)
                     else
                       items.filter_map { |item| item_local_name(item) }
                     end
          names.concat(exported)
        end
        cache[cache_key] = names.uniq(&:safe_downcase)
      end

      def local_names(schema)
        return [] unless schema

        collections = [schema.types, schema.entities, schema.functions,
                       schema.procedures, schema.constants]
        collections.flat_map { |collection| Array(collection).filter_map(&:id) }
      end

      def find_local(schema, name)
        return nil unless schema

        key = name.to_s.safe_downcase
        collections = [schema.types, schema.entities, schema.functions,
                       schema.procedures, schema.constants]
        collections.each do |collection|
          found = Array(collection).find do |declaration|
            declaration.id&.safe_downcase == key
          end
          return found if found
        end
        nil
      end

      def item_local_name(item)
        return item.id if item.id

        item.ref&.id
      end

      def usable_kind?(kind, declaration)
        allowed = if kind == Model::Declarations::Interface::REFERENCE
                    REFERENCE_ITEM_KINDS
                  else
                    USE_ITEM_KINDS
                  end
        allowed.any? { |klass| declaration.is_a?(klass) }
      end

      def qualify(schema, name)
        return name.to_s.upcase unless schema&.id

        "#{schema.id.upcase}.#{name.to_s.upcase}"
      end
    end
  end
end
