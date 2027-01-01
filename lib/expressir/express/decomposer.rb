# frozen_string_literal: true

module Expressir
  module Express
    # Decomposes one ISO 10303-11:1994 longform schema into modular
    # short-form schemas linked with USE FROM / REFERENCE FROM
    # interfaces — the reverse direction of {Shtolo}.
    #
    # A decomposition plan assigns each longform declaration to a target
    # schema:
    #
    #   plan = { "root" => ["thing"], "support" => ["label"] }
    #
    # Declarations not named in the plan stay in the root schema. With no
    # plan, SHTOLO's Annex G.NM.1 clash munging (`<schema>_dot_<name>`)
    # is recovered: munged declarations are grouped under the schema
    # named by their prefix (casing taken from the G.1.10 provenance
    # remark when present) and un-munged to their original names;
    # everything else stays in the root schema.
    #
    # Interfaces are derived from the declaration dependencies:
    #   * entities are always imported with USE FROM (so they can be
    #     subtyped and the G.1.6 dependent-instantiability rule is not
    #     re-triggered by a REFERENCE FROM entity);
    #   * types, constants, functions and procedures are imported with
    #     REFERENCE FROM;
    #   * a local-name collision (only possible after un-munging) is
    #     resolved with an interface item alias (`item AS alias`) and
    #     references in that schema are rewritten to the alias.
    #
    # Remarks, constants, type/entity/rule/function boundaries and
    # subtype constraints travel with their declarations; schema-level
    # remarks/header/version stay on the root schema.
    class Decomposer
      # Raised for plans that cannot be applied (unknown declaration,
      # duplicate assignment, a SUBTYPE_CONSTRAINT separated from its
      # entity, or a declaration kind that cannot be interfaced).
      class Error < StandardError; end

      MUNGED = /\A([A-Za-z_][A-Za-z0-9_]*)_dot_([A-Za-z_][A-Za-z0-9_]*)\z/
      COLLECTIONS = %i[constants types entities subtype_constraints functions
                       rules procedures].freeze
      INTERFACE_KINDS = {
        Model::Declarations::Entity => :use,
        Model::Declarations::Type => :reference,
        Model::Declarations::Constant => :reference,
        Model::Declarations::Function => :reference,
        Model::Declarations::Procedure => :reference,
      }.freeze
      QUALIFIED = /\A([A-Za-z_][A-Za-z0-9_]*)\.([A-Za-z_][A-Za-z0-9_]*)\z/

      # Root schema first, then the support schemas in id order.
      attr_reader :schemas, :root_schema, :assignments, :imports

      # `schema`   — a longform Schema (or a model with `.schemas`).
      # `plan`     — nil (automatic prefix grouping) or a Hash mapping
      #              target schema id => declaration names (longform
      #              ids). Accepts `{ "schemas" => {...}, "root" => ...,
      #              "unmunge" => ... }` as well.
      # `root_name`— id of the root schema (default: the longform schema
      #              id; for an explicit plan the plan's root key).
      # `unmunge`  — restore `<schema>_dot_<name>` declarations to
      #              `<name>` when placed in the schema named by the
      #              prefix. Defaults to true for automatic grouping and
      #              false for an explicit plan.
      def initialize(schema, plan: nil, root_name: nil, unmunge: nil)
        @input = schema
        @plan = plan
        @root_name = root_name
        @unmunge = unmunge
        @schemas = []
        @assignments = {}
        @imports = {}
      end

      def decompose
        @schema = normalize_schema(@input)
        declarations = all_declarations(@schema)
        decl_index = index_declarations(declarations)
        plan_map, plan_root, plan_unmunge = normalize_plan
        @unmunge = plan_unmunge if !plan_unmunge.nil?
        @unmunge = @plan.nil? if @unmunge.nil?
        root_id = plan_map ? determine_root(plan_map, plan_root) : (@root_name || @schema.id)
        assignment = plan_map || auto_plan(declarations, root_id, decl_index)
        owners, explicit = assign_owners(assignment, declarations, decl_index,
                                         root_id)
        co_locate_constraints!(declarations, owners, explicit, decl_index)
        schema_ids = order_schema_ids(root_id, owners)
        local_names = decide_local_names(declarations, owners, schema_ids)
        build_schemas(schema_ids, root_id, declarations, owners, local_names,
                      decl_index)
        self
      end

      # Alias of the root schema (mirrors Shtolo's `#schema`).
      def schema
        @schemas.first
      end

      # Hash target schema id => formatted short-form EXPRESS text,
      # root schema first.
      def schema_texts
        @schemas.to_h do |item|
          [item.id, Expressir::Express::Formatter.format(item)]
        end
      end

      # All decomposed schemas as one multi-schema EXPRESS document.
      def text
        schema_texts.values.join("\n\n")
      end

      private

      def normalize_schema(input)
        case input
        when Model::Declarations::Schema
          input
        when Model::ExpFile, Model::Repository
          schemas = Array(input.schemas).compact
          raise Error, "input contains no schema" if schemas.empty?

          schemas.first
        else
          raise Error, "expected a longform schema, got #{input.class}"
        end
      end

      def all_declarations(schema)
        COLLECTIONS.flat_map { |name| Array(schema.public_send(name)).compact }
      end

      def index_declarations(declarations)
        index = {}
        declarations.each do |decl|
          next unless decl.id

          key = decl.id.safe_downcase
          if index.key?(key)
            raise Error, "ambiguous longform declaration '#{decl.id}'"
          end

          index[key] = decl
        end
        index
      end

      def normalize_plan
        return [nil, nil, nil] if @plan.nil?

        unless @plan.is_a?(Hash)
          raise Error, "decomposition plan must be a Hash"
        end

        map = {}
        root = nil
        unmunge = nil
        if @plan.key?("schemas") || @plan.key?(:schemas)
          wrapped = @plan["schemas"] || @plan[:schemas]
          unless wrapped.is_a?(Hash)
            raise Error, "plan 'schemas' must be a Hash"
          end

          root = @plan["root"] || @plan[:root]
          unmunge = @plan["unmunge"].nil? ? @plan[:unmunge] : @plan["unmunge"]
          merge_plan_entries(map, wrapped)
        else
          merge_plan_entries(map, @plan)
        end
        [map, root, unmunge]
      end

      def merge_plan_entries(map, source)
        source.each do |schema_id, names|
          unless schema_id.is_a?(String) || schema_id.is_a?(Symbol)
            raise Error, "plan schema ids must be strings"
          end

          id = schema_id.to_s
          if map.keys.any? { |existing| existing.safe_downcase == id.safe_downcase }
            raise Error, "plan names schema '#{id}' more than once"
          end

          list = names.is_a?(Array) ? names : [names]
          map[id] = list.compact.map(&:to_s)
        end
      end

      def determine_root(plan_map, plan_root)
        explicit = @root_name || plan_root
        if explicit
          match = plan_map.keys.find do |key|
            key.safe_downcase == explicit.to_s.safe_downcase
          end
          return match || explicit.to_s
        end

        existing = plan_map.keys.find do |key|
          key.safe_downcase == @schema.id.safe_downcase
        end
        return existing if existing

        root_key = plan_map.keys.find { |key| key.safe_downcase == "root" }
        return root_key if root_key

        plan_map.keys.first || @schema.id
      end

      # Declarations assigned to `root_id` purely because nothing else
      # claimed them are implicit; subtype constraints without an
      # explicit plan assignment follow their entity.
      def assign_owners(assignment, declarations, decl_index, root_id)
        owners = {}
        explicit = {}
        assignment.each do |schema_id, names|
          Array(names).each do |name|
            key = name.safe_downcase
            unless decl_index.key?(key)
              raise Error,
                    "plan assigns unknown declaration '#{name}' to schema '#{schema_id}'"
            end

            if owners.key?(key)
              raise Error, "declaration '#{decl_index[key].id}' assigned more than once"
            end

            owners[key] = schema_id
            explicit[key] = true
          end
        end
        root_id = root_id.to_s
        declarations.each do |decl|
          key = decl.id.safe_downcase
          owners[key] ||= root_id
        end
        [owners, explicit]
      end

      def co_locate_constraints!(declarations, owners, explicit, decl_index)
        declarations.each do |decl|
          next unless decl.is_a?(Model::Declarations::SubtypeConstraint)

          key = decl.id.safe_downcase
          entity_name = ModelOps.ref_id(decl.applies_to)
          next unless entity_name

          entity_key = entity_name.safe_downcase
          next unless decl_index[entity_key]

          entity_owner = owners[entity_key]
          next if owners[key].safe_downcase == entity_owner.safe_downcase

          if explicit[key]
            raise Error,
                  "SUBTYPE_CONSTRAINT '#{decl.id}' must be declared in the " \
                  "same schema as its entity '#{decl_index[entity_key].id}' " \
                  "(schema '#{entity_owner}')"
          end

          owners[key] = entity_owner
        end
      end

      def order_schema_ids(root_id, owners)
        display = {}
        owners.each_value do |id|
          display[id.safe_downcase] ||= id
        end
        display[root_id.safe_downcase] = root_id
        used = owners.values.map(&:safe_downcase).uniq
        used << root_id.safe_downcase
        rest = used.uniq - [root_id.safe_downcase]
        [root_id, *rest.sort.map { |key| display[key] || key }]
      end

      # ---- automatic grouping ----

      def provenance_schema_names
        items = Array(@schema.remark_items)
        provenance = items.find { |item| item.id.to_s.safe_downcase == "provenance" }
        return [] unless provenance

        Array(provenance.remarks).filter_map do |line|
          match = /\Aschema\s*=\s*([A-Za-z_][A-Za-z0-9_]*)/i.match(line.to_s.strip)
          match && match[1]
        end
      end

      def auto_plan(declarations, root_id, _decl_index)
        known = provenance_schema_names
        by_prefix = known.to_h { |name| [name.safe_downcase, name] }
        groups = Hash.new { |hash, key| hash[key] = [] }
        declarations.each do |decl|
          match = MUNGED.match(decl.id.to_s)
          next unless match

          prefix = match[1]
          next if !known.empty? && !by_prefix.key?(prefix.safe_downcase)

          schema_id = by_prefix[prefix.safe_downcase] || prefix
          next if schema_id.safe_downcase == root_id.safe_downcase

          groups[schema_id] << decl.id
        end
        plan = { root_id => [] }
        groups.keys.sort_by(&:safe_downcase).each do |id|
          plan[id] = groups[id]
        end
        plan
      end

      # ---- local names ----

      def decide_local_names(declarations, owners, schema_ids)
        schema_lookup = schema_ids.to_h { |id| [id.safe_downcase, id] }
        by_schema = Hash.new { |hash, key| hash[key] = [] }
        declarations.each do |decl|
          key = decl.id.safe_downcase
          by_schema[owners[key].safe_downcase] << decl
        end

        result = {}
        by_schema.each do |schema_key, decls|
          schema_id = schema_lookup[schema_key]
          candidates = {}
          decls.each do |decl|
            key = decl.id.safe_downcase
            candidate = decl.id
            if @unmunge
              match = MUNGED.match(decl.id.to_s)
              if match && match[1].safe_downcase == schema_id.safe_downcase
                candidate = match[2]
              end
            end
            candidates[key] = candidate
          end

          used = {}
          ordered = decls.sort_by do |decl|
            key = decl.id.safe_downcase
            [candidates[key].safe_downcase == key ? 0 : 1, key]
          end
          ordered.each do |decl|
            key = decl.id.safe_downcase
            candidate = candidates[key]
            candidate = decl.id if used.key?(candidate.safe_downcase)
            used[candidate.safe_downcase] = key
            result[key] = candidate
          end
        end
        result
      end

      # ---- schema construction ----

      def build_schemas(schema_ids, root_id, declarations, owners, local_names,
                        decl_index)
        known_prefixes = provenance_schema_names.map(&:safe_downcase)
        known_prefixes << @schema.id.safe_downcase
        known_prefixes.concat(schema_ids.map(&:safe_downcase))
        known_prefixes.uniq!

        ordered_copies = {}
        states = {}

        schema_ids.each do |schema_id|
          schema_key = schema_id.safe_downcase
          decls = declarations.select do |decl|
            owners[decl.id.safe_downcase].safe_downcase == schema_key
          end
          state = new_state(schema_id, decls, local_names)
          copies = {}
          decls.each do |decl|
            key = decl.id.safe_downcase
            copy = copy_declaration(decl, key, state, owners, local_names,
                                    decl_index, known_prefixes, root_id)
            copies[key] = copy
          end
          ordered_copies[schema_id] = copies
          states[schema_id] = state
        end

        @schemas = schema_ids.map do |schema_id|
          schema_key = schema_id.safe_downcase
          decls = declarations.select do |decl|
            owners[decl.id.safe_downcase].safe_downcase == schema_key
          end
          copies = ordered_copies[schema_id]
          build_schema(schema_id, root_id, decls, copies, states[schema_id],
                       owners, local_names)
        end
        @root_schema = @schemas.first
        @schemas
      end

      def new_state(schema_id, decls, local_names)
        state = {
          schema_id: schema_id,
          bound_by_key: {},
          bound_names: {},
          imports: {},
        }
        decls.each do |decl|
          key = decl.id.safe_downcase
          local = local_names[key]
          state[:bound_by_key][key] = local
          state[:bound_names][local.safe_downcase] = key
        end
        state
      end

      def copy_declaration(decl, key, state, owners, local_names, decl_index,
                           known_prefixes, root_id)
        copy = ModelOps.deep_copy(decl)
        copy.id = local_names[key] if copy.is_a?(Model::HasId)
        reference = lambda do |id|
          target_key = id.safe_downcase
          target = decl_index[target_key]
          next nil unless target

          owner_id = owners[target_key]
          if owner_id.safe_downcase == state[:schema_id].safe_downcase
            preserve_case(id, local_names[target_key])
          else
            bound = bind_external(state, target_key, owner_id,
                                  local_names[target_key], target)
            preserve_case(id, bound)
          end
        end
        string = lambda do |value|
          rewrite_qualified_string(value, owners, local_names, decl_index,
                                   known_prefixes, root_id)
        end
        ModelOps.rewrite_references!(copy, reference: reference, string: string)
        copy
      end

      def bind_external(state, target_key, owner_id, desired, target)
        existing = state[:bound_by_key][target_key]
        return existing if existing

        desired_key = desired.safe_downcase
        bound = if state[:bound_names].key?(desired_key)
                  alias_for(state, target, desired)
                else
                  desired
                end
        raise Error, "cannot find a free alias for '#{desired}'" unless bound

        state[:bound_by_key][target_key] = bound
        state[:bound_names][bound.safe_downcase] = target_key
        kind = interface_kind(target)
        target_id = canonical_schema_id(owner_id, state)
        lists = (state[:imports][target_id] ||= { use: [], reference: [] })
        lists[kind] << {
          ref: desired,
          as: bound.safe_downcase == desired.safe_downcase ? nil : bound,
          bound: bound,
        }
        bound
      end

      def canonical_schema_id(owner_id, _state)
        owner_id
      end

      def alias_for(state, target, desired)
        return target.id unless state[:bound_names].key?(target.id.safe_downcase)

        index = 1
        loop do
          candidate = "#{desired}_#{index}"
          return candidate unless state[:bound_names].key?(candidate.safe_downcase)

          index += 1
        end
      end

      def interface_kind(target)
        kind = INTERFACE_KINDS[target.class]
        unless kind
          raise Error,
                "declaration '#{target.id}' (#{target.class.name.split('::').last}) " \
                "cannot be imported through an interface"
        end

        kind
      end

      def rewrite_qualified_string(value, owners, local_names, decl_index,
                                   known_prefixes, root_id)
        raw = value.to_s
        head, rest = raw.split(".", 2)
        return nil unless head && rest
        return nil unless known_prefixes.include?(head.safe_downcase)

        # Keep a trailing dot: a qualified string may be the first
        # fragment of a concatenated entity name (`'SCHEMA.ENTITY.' + ...`).
        segments = rest.split(".", -1)
        first_key = segments.first.to_s.safe_downcase
        target = decl_index[first_key]
        if target
          owner_id = owners[first_key]
          segments[0] = local_names[first_key]
          return "#{owner_id}.#{segments.join('.')}"
        end
        "#{root_id}.#{rest}"
      end

      def preserve_case(current, replacement)
        return replacement if replacement.nil?

        current == current.upcase ? replacement.upcase : replacement
      end

      def build_schema(schema_id, root_id, decls, copies, state, owners,
                       local_names)
        root = schema_id.safe_downcase == root_id.safe_downcase
        interfaces = build_interfaces(state)
        @imports[schema_id] = summarize_interfaces(interfaces)
        @assignments[schema_id] = decls.map { |decl| local_names[decl.id.safe_downcase] }

        collections = COLLECTIONS.to_h do |collection|
          items = Array(@schema.public_send(collection)).filter_map do |decl|
            key = decl.id.safe_downcase
            copies[key] if owners[key].safe_downcase == schema_id.safe_downcase
          end
          [collection, items]
        end

        Model::Declarations::Schema.new(
          id: schema_id,
          version: root && @schema.version ? ModelOps.deep_copy(@schema.version) : nil,
          header: root ? @schema.header : nil,
          interfaces: interfaces,
          remarks: root ? Array(@schema.remarks).dup : [],
          remark_items: root ? Array(@schema.remark_items).map { |item| ModelOps.deep_copy(item) } : [],
          declaration_order: declaration_order_for(schema_id, owners, local_names),
          **collections,
        )
      end

      def declaration_order_for(schema_id, owners, local_names)
        order = Array(@schema.declaration_order)
        return [] if order.empty?

        order.filter_map do |id|
          key = id.to_s.safe_downcase
          next unless owners[key]
          next unless owners[key].safe_downcase == schema_id.safe_downcase

          local_names[key]
        end
      end

      def build_interfaces(state)
        state[:imports].keys.sort_by(&:safe_downcase).flat_map do |target_id|
          lists = state[:imports][target_id]
          [
            *interface_clause(Model::Declarations::Interface::USE, target_id,
                              lists[:use]),
            *interface_clause(Model::Declarations::Interface::REFERENCE,
                              target_id, lists[:reference]),
          ]
        end
      end

      def interface_clause(kind, target_id, items)
        return [] if items.empty?

        [Model::Declarations::Interface.new(
          kind: kind,
          schema: Model::References::SimpleReference.new(id: target_id),
          items: items.sort_by { |item| item[:bound].safe_downcase }.map do |item|
            Model::Declarations::InterfaceItem.new(
              ref: Model::References::SimpleReference.new(id: item[:ref]),
              id: item[:as],
            )
          end,
        )]
      end

      def summarize_interfaces(interfaces)
        interfaces.map do |interface|
          {
            "kind" => interface.kind,
            "schema" => interface.schema&.id,
            "items" => Array(interface.items).map do |item|
              {
                "name" => item.ref&.id,
                "as" => item.id,
              }
            end,
          }
        end
      end
    end
  end
end
