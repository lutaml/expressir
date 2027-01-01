# frozen_string_literal: true

module Expressir
  module Express
    # ISO 10303-11 edition migration transforms (1994 <-> 2004).
    #
    # Upgrade (1994 -> 2004):
    # * Rewrites the Annex K deprecated inline supertype constraint
    #   (`SUPERTYPE OF (...)` / `ABSTRACT SUPERTYPE OF (...)`) into a
    #   separate SUBTYPE_CONSTRAINT declaration (clause 9.7), keeping the
    #   entity's ABSTRACT SUPERTYPE declaration. Every entity supertype
    #   expression is moved; the generated constraint id is
    #   `<entity>_subtype_constraint`, disambiguated deterministically.
    #
    # Downgrade (2004 -> 1994), following ISO 10303-11:2004 Annex G:
    # * Folds EXTENSIBLE / BASED_ON enumerations and selects into
    #   non-extensible types (G.2.3/G.2.4): the base type receives the
    #   full domain and every extending type becomes a defined type over
    #   its base with local WHERE rules excluding items outside its
    #   domain.
    # * Moves SUBTYPE_CONSTRAINT supertype expressions and ABSTRACT
    #   SUPERTYPE onto the entity and converts TOTAL_OVER into a global
    #   RULE `total_over_<constraint>` (G.2.5).
    # * Converts bare `ABSTRACT` entities to `ABSTRACT SUPERTYPE`
    #   (G.2.6) and GENERIC_ENTITY formal parameters, local variables and
    #   return types to GENERIC (G.2.6).
    #
    # Constructs with no standard-conforming in-place mapping (Annex G
    # needs the multi-schema stage 1 merge or a redeclaration analysis)
    # are left unchanged and reported as error diagnostics carrying the
    # clause, never dropped silently. The transforms mutate the given
    # model in place and render deterministic EXPRESS via the Formatter,
    # so attached remarks travel with the nodes they belong to.
    class DialectMigration
      DECLARATION_COLLECTIONS = %i[
        types entities functions procedures rules constants subtype_constraints
      ].freeze
      SCOPED_COLLECTIONS = %i[
        types entities functions procedures constants subtype_constraints
      ].freeze
      MAX_IDENTIFIER_RETRIES = 10_000

      Diagnostic = Struct.new(:id, :severity, :schema, :declaration, :clause,
                              :message, keyword_init: true) do
        def error?
          severity == :error
        end

        def warning?
          severity == :warning
        end

        def to_h
          {
            "id" => id.to_s,
            "severity" => severity.to_s,
            "schema" => schema,
            "declaration" => declaration,
            "clause" => clause,
            "message" => message,
          }
        end
      end

      Result = Struct.new(:from, :to, :model, :text, :diagnostics, :changed,
                          keyword_init: true) do
        def changed?
          changed
        end

        def complete?
          diagnostics.none?(&:error?)
        end

        def errors
          diagnostics.select(&:error?)
        end

        def warnings
          diagnostics.select(&:warning?)
        end

        def to_h
          {
            "from" => from.to_s,
            "to" => to.to_s,
            "changed" => changed?,
            "complete" => complete?,
            "text" => text,
            "diagnostics" => diagnostics.map(&:to_h),
          }
        end
      end

      class << self
        # Migrates +input+ from one edition to the other.
        #
        # @param input [String, Model::Declarations::Schema,
        #   Model::ExpFile, Model::Repository] EXPRESS source or a parsed
        #   model (mutated in place)
        # @param from [String, Symbol] source edition
        # @param to [String, Symbol] target edition
        # @param formatter [Formatter, nil] formatter used for +Result#text+
        # @return [Result]
        def migrate(input, from:, to:, formatter: nil)
          new(input, from: from, to: to, formatter: formatter).run
        end

        # 1994 -> 2004.
        def upgrade(input, formatter: nil)
          migrate(input, from: Dialect::EDITION_1994,
                         to: Dialect::EDITION_2004, formatter: formatter)
        end

        # 2004 -> 1994.
        def downgrade(input, formatter: nil)
          migrate(input, from: Dialect::EDITION_2004,
                         to: Dialect::EDITION_1994, formatter: formatter)
        end
      end

      def initialize(input, from:, to:, formatter: nil)
        @from = Dialect.normalize(from)
        @to = Dialect.normalize(to)
        @formatter = formatter || Formatter.new
        @diagnostics = []
        @changed = false
        @model, @schemas = normalize_input(input)
      end

      def run
        if @from != @to
          @schemas.each { |schema| migrate_schema(schema) }
          wire_and_invalidate! if @changed
        end
        Result.new(
          from: @from,
          to: @to,
          model: @model,
          text: @formatter.format(@model),
          diagnostics: @diagnostics,
          changed: @changed,
        )
      end

      private

      def normalize_input(input)
        case input
        when String
          file = Parser.from_exp(input)
          [file, Array(file.schemas).compact]
        when Model::Declarations::Schema
          [input, [input]]
        when Model::ExpFile, Model::Repository
          [input, Array(input.schemas).compact]
        else
          raise UsageError,
                "migrate expects EXPRESS source or a Schema, ExpFile or Repository"
        end
      end

      def migrate_schema(schema)
        if @from == Dialect::EDITION_1994
          upgrade_schema(schema)
        else
          downgrade_schema(schema)
        end
      end

      def wire_and_invalidate!
        @schemas.each { |schema| schema.wire_parents(schema.parent) }
        case @model
        when Model::ExpFile
          @model.invalidate_retained_wire!
        when Model::Repository
          @model.files.compact.each(&:invalidate_retained_wire!)
        end
      end

      # ---- 1994 -> 2004: inline supertype constraints -> SUBTYPE_CONSTRAINT ----

      def upgrade_schema(schema)
        scope_containers(schema).each { |scope| upgrade_scope(scope, schema) }
      end

      def scope_containers(schema)
        scopes = [schema]
        collect_nested_scopes(schema, scopes)
        scopes
      end

      def collect_nested_scopes(container, scopes)
        nested = [*Array(container.functions), *Array(container.procedures)]
        nested.concat(Array(container.rules)) if
          container.is_a?(Model::Declarations::Schema)
        nested.each do |child|
          scopes << child
          collect_nested_scopes(child, scopes)
        end
      end

      def upgrade_scope(scope, schema)
        entities = Array(scope.entities)
        return if entities.empty?

        used = declaration_names_for(schema, scope)
        entities.each do |entity|
          expression = entity.supertype_expression
          next unless expression
          next unless entity.id

          id = unique_name("#{entity.id}_subtype_constraint", used)
          used[id.safe_downcase] = true
          constraint = Model::Declarations::SubtypeConstraint.new(
            id: id,
            applies_to: Model::References::SimpleReference.new(id: entity.id),
            abstract: false,
            total_over: [],
            supertype_expression: expression,
          )
          entity.supertype_expression = nil
          scope.subtype_constraints =
            [*Array(scope.subtype_constraints), constraint]
          append_declaration_order(scope, id)
          @changed = true
        end
      end

      # ---- 2004 -> 1994 ----

      def downgrade_schema(schema)
        fold_constructed_types(schema)
        downgrade_subtype_constraints(schema)
        report_nested_2004_constructs(schema)
        convert_generic_entities(schema)
        normalize_abstract_entities(schema)
      end

      # ---- Annex G G.2.2/G.2.3/G.2.4: extensible constructed types ----

      def fold_constructed_types(schema)
        types = Array(schema.types)
        constructed = types.select { |type| constructed_2004?(type) }
        return if constructed.empty?

        positions = types.each_with_index.to_h { |type, i| [type, i] }
        index = type_index(types)
        parent_of = {}.compare_by_identity
        children = Hash.new { |hash, key| hash[key] = [] }
        broken = {}.compare_by_identity
        external_extenders = external_extender_ids(schema)

        constructed.each do |node|
          if external_extenders.key?(node.id&.safe_downcase)
            report_external_extender(schema, node)
            broken[node] = true
            next
          end
          base_ref = constructed_based_on(node)
          next unless base_ref

          base = index[base_ref.id&.safe_downcase]
          if base.nil?
            report_based_on_failure(schema, node, base_ref.id)
            broken[node] = true
          elsif !constructed_underlying?(base.underlying_type) ||
              constructed_kind(node) != constructed_kind(base)
            report_invalid_base_kind(schema, node, base)
            broken[node] = true
          elsif !constructed_extensible?(base)
            report_non_extensible_base(schema, node, base)
            broken[node] = true
          else
            parent_of[node] = base
            children[base] << node
          end
        end
        children.each_value do |list|
          list.sort_by! { |type| positions.fetch(type) }
        end

        roots = constructed.select do |node|
          !broken[node] && !parent_of.key?(node)
        end
        reachable = reachable_nodes(roots, children, broken)
        constructed.each do |node|
          next if reachable[node] || broken[node]

          if cyclic_extension?(node, parent_of)
            report_cyclic_extension(schema, node)
          else
            report_blocked_chain(schema, node, parent_of[node])
          end
          broken[node] = true
        end

        roots.sort_by { |type| positions.fetch(type) }.each do |root|
          convert_constructed_tree(schema, root, children, parent_of)
        end
      end

      def type_index(types)
        types.each_with_object({}) do |type, index|
          key = type.id&.safe_downcase
          index[key] = type if key
        end
      end

      def constructed_2004?(type)
        underlying = type.underlying_type
        return false unless constructed_underlying?(underlying)

        underlying.extensible == true ||
          !underlying.based_on.nil? ||
          (underlying.is_a?(Model::DataTypes::Select) &&
            underlying.generic_entity == true)
      end

      def external_extender_ids(schema)
        ids = {}
        @schemas.each do |other|
          next if other.equal?(schema)

          Array(other.types).each do |type|
            ref = constructed_based_on(type)
            next unless ref&.id

            ids[original_resource_name(other, ref.id).safe_downcase] = true
          end
        end
        ids
      end

      def original_resource_name(schema, id)
        key = id.safe_downcase
        return id if declaration_named?(schema, key)

        Array(schema.interfaces).each do |interface|
          Array(interface.items).each do |item|
            local = item.id || item.ref&.id
            next unless local&.safe_downcase == key

            return item.ref&.id || local
          end
        end
        id
      end

      def constructed_underlying?(underlying)
        underlying.is_a?(Model::DataTypes::Enumeration) ||
          underlying.is_a?(Model::DataTypes::Select)
      end

      def constructed_based_on(type)
        underlying = type.underlying_type
        return nil unless constructed_underlying?(underlying)

        underlying.based_on
      end

      def constructed_kind(type)
        if type.underlying_type.is_a?(Model::DataTypes::Enumeration)
          :enumeration
        else
          :select
        end
      end

      def constructed_extensible?(type)
        type.underlying_type.extensible == true
      end

      def reachable_nodes(roots, children, broken)
        reachable = {}.compare_by_identity
        queue = roots.dup
        until queue.empty?
          node = queue.shift
          next if reachable[node] || broken[node]

          reachable[node] = true
          children[node].each { |child| queue << child }
        end
        reachable
      end

      def cyclic_extension?(node, parent_of)
        seen = {}.compare_by_identity
        current = node
        while current
          return true if seen[current]

          seen[current] = true
          current = parent_of[current]
        end
        false
      end

      def convert_constructed_tree(schema, root, children, parent_of)
        order = tree_order(root, children)
        full_items, duplicates = collect_domain_items(order)
        if full_items.empty?
          report_empty_domain(schema, root)
          return
        end

        direct_keys = direct_key_map(order)
        domain_keys = domain_key_map(order, direct_keys, parent_of, children)
        apply_tree_conversion(schema, root, order, full_items, domain_keys,
                              parent_of, duplicates)
        report_fold_warning(schema, root, order)
        @changed = true
      end

      def tree_order(root, children)
        order = []
        queue = [root]
        until queue.empty?
          node = queue.shift
          order << node
          queue.concat(children[node])
        end
        order
      end

      # Returns [full_domain_items, duplicate_remarks]. The full domain is
      # the BFS union of every tree node's direct items (Annex G examples:
      # base items first, then extenders level by level in declaration
      # order), deduplicated case-insensitively on the first occurrence.
      def collect_domain_items(order)
        full_items = []
        seen = {}
        duplicates = []
        order.each do |node|
          constructed_items(node).each do |item|
            id = item_id(item)
            next unless id

            key = id.safe_downcase
            if seen.key?(key)
              duplicates << [node, item]
              next
            end
            seen[key] = true
            full_items << item
          end
        end
        [full_items, duplicates]
      end

      def constructed_items(node)
        underlying = node.underlying_type
        return [] unless constructed_underlying?(underlying)

        Array(underlying.items).compact
      end

      def item_id(item)
        case item
        when Model::DataTypes::EnumerationItem, Model::References::SimpleReference
          item.id
        end
      end

      def direct_key_map(order)
        order.each_with_object({}.compare_by_identity) do |node, map|
          map[node] = constructed_items(node).filter_map do |item|
            item_id(item)&.safe_downcase
          end.uniq
        end
      end

      # Annex G G.2.3/G.2.4: a node's 2004 domain is its own direct items,
      # its extensible ancestors' direct items and its extenders' domains,
      # so its keys are those of every tree node comparable to it.
      def domain_key_map(order, direct_keys, parent_of, children)
        order.each_with_object({}.compare_by_identity) do |node, map|
          keys = []
          current = node
          while current
            keys.concat(direct_keys[current])
            current = parent_of[current]
          end
          collect_descendant_keys(node, children, keys)
          map[node] = keys.uniq
        end
      end

      def collect_descendant_keys(node, children, keys)
        children[node].each do |child|
          keys.concat(constructed_items(child).filter_map do |item|
            item_id(item)&.safe_downcase
          end)
          collect_descendant_keys(child, children, keys)
        end
      end

      def apply_tree_conversion(schema, root, order, full_items, domain_keys,
                                parent_of, duplicates)
        root_underlying = root.underlying_type
        root_underlying.items = full_items
        clear_constructed_flags(root_underlying)

        order[1..].each do |node|
          underlying = node.underlying_type
          new_underlying = underlying.based_on
          # The direct base type already carries the exclusions of the
          # ancestor chain (it becomes a defined type over its own base),
          # so only items its domain admits and this node's does not are
          # excluded here (Annex G examples: specific_approval needs no
          # WHERE rule over domain2_approval).
          parent_keys = domain_keys[parent_of[node]]
          node_keys = domain_keys[node]
          exclusions = full_items.select do |item|
            key = item_id(item).safe_downcase
            parent_keys.include?(key) && !node_keys.include?(key)
          end
          append_exclusion_rules(schema, node, exclusions)
          transfer_untagged_remarks(underlying, new_underlying)
          node.underlying_type = new_underlying
        end
        duplicates.each do |node, item|
          carry_item_remarks(node, item)
        end
      end

      def clear_constructed_flags(underlying)
        case underlying
        when Model::DataTypes::Enumeration
          underlying.extensible = nil
          underlying.based_on = nil
        when Model::DataTypes::Select
          underlying.extensible = nil
          underlying.generic_entity = nil
          underlying.based_on = nil
        end
      end

      def append_exclusion_rules(schema, node, exclusions)
        return if exclusions.empty?

        specs = []
        used = existing_where_labels(node)
        exclusions.each do |item|
          label = next_where_rule_label(used)
          used[label.safe_downcase] = true
          specs << [label, exclusion_expression(schema, node, item)]
        end
        parsed = parse_where_rules(specs)
        node.where_rules = [*Array(node.where_rules), *parsed]
      end

      def existing_where_labels(owner)
        Array(owner.where_rules).each_with_object({}) do |rule, map|
          map[rule.id.safe_downcase] = true if rule.id
        end
      end

      def next_where_rule_label(used)
        index = 1
        loop do
          label = "wr#{index}"
          return label unless used[label.safe_downcase]

          index += 1
          if index > MAX_IDENTIFIER_RETRIES
            raise Error, "cannot allocate a WHERE rule label on TYPE"
          end
        end
      end

      def exclusion_expression(schema, node, item)
        id = item_id(item)
        case constructed_kind(node)
        when :enumeration
          "SELF <> #{id}"
        when :select
          "NOT ('#{qualified_reference(schema, id)}' IN TYPEOF(SELF))"
        end
      end

      def parse_where_rules(specs)
        body = specs.map { |label, expression| "#{label} : #{expression};" }.join("\n")
        source = <<~EXP
          SCHEMA __migration__;
          ENTITY __migration_entity__;
          WHERE
          #{body}
          END_ENTITY;
          END_SCHEMA;
        EXP
        Parser.from_exp(source, skip_references: true)
          .schemas.first.entities.first.where_rules
      end

      def transfer_untagged_remarks(from, to)
        return unless from.is_a?(Model::ModelElement)
        return unless to.is_a?(Model::ModelElement)

        remarks = Array(from.untagged_remarks)
        return if remarks.empty?

        to.untagged_remarks = [*Array(to.untagged_remarks), *remarks]
      end

      # A duplicate item is dropped from the merged domain; its remarks
      # move to the owning type declaration so no source remark is lost.
      def carry_item_remarks(target, item)
        remarks = Array(item.untagged_remarks)
        unless remarks.empty?
          lifted = remarks.map { |remark| lifted_remark(remark) }
          target.untagged_remarks = [*Array(target.untagged_remarks), *lifted]
        end
        return unless item.is_a?(Model::DataTypes::EnumerationItem)

        items = Array(item.remark_items)
        unless items.empty?
          target.remark_items = [*Array(target.remark_items), *items]
        end
        texts = Array(item.remarks)
        return if texts.empty?

        target.remarks = [*Array(target.remarks), *texts]
      end

      def lifted_remark(remark)
        return remark unless remark.is_a?(Model::RemarkInfo)

        Model::RemarkInfo.new(
          text: remark.text,
          format: remark.format,
          tag: remark.tag,
          placement: Model::RemarkPlacement::LEADING,
          region: nil,
          source_offset: remark.source_offset,
        )
      end

      def report_fold_warning(schema, root, order)
        if constructed_kind(root) == :enumeration
          add_warning(
            :migration_enumeration_folded, schema, root.id,
            "8.4.1; Annex G G.2.3",
            "TYPE #{root.id}: EXTENSIBLE ENUMERATION tree (#{order.size} " \
            "declaration(s)) folded to an ISO 10303-11:1994 non-extensible " \
            "ENUMERATION; the merged item order is deterministic, and 1994 " \
            "enumeration values are ordered by it (Annex G G.2.3)"
          )
        else
          add_warning(
            :migration_select_folded, schema, root.id,
            "8.4.2; Annex G G.2.4",
            "TYPE #{root.id}: EXTENSIBLE SELECT tree (#{order.size} " \
            "declaration(s)) folded to an ISO 10303-11:1994 non-extensible " \
            "SELECT; extending types became defined types with local WHERE " \
            "exclusions (Annex G G.2.4)"
          )
        end
      end

      # ---- diagnostics for unsupported constructed-type folds ----

      def report_external_extender(schema, node)
        add_error(
          :migration_unsupported_cross_schema_based_on, schema, node.id,
          constructed_clause(node),
          "TYPE #{node.id}: a type in another schema is declared BASED_ON " \
          "'#{node.id}'; cross-schema folding requires the Annex G stage 1 " \
          "single-schema merge (clause #{constructed_clause(node)}; Annex G " \
          "G.1); left unchanged"
        )
      end

      def report_based_on_failure(schema, node, ref)
        other = external_type_schema(schema, ref)
        if other
          add_error(
            :migration_unsupported_cross_schema_based_on, schema, node.id,
            constructed_clause(node),
            "TYPE #{node.id}: BASED_ON '#{ref}' is declared in schema '#{other.id}'; cross-schema " \
            "folding requires the Annex G stage 1 single-schema merge " \
            "(clause #{constructed_clause(node)}; Annex G G.1); left unchanged"
          )
        else
          add_error(
            :migration_unsupported_unresolved_based_on, schema, node.id,
            constructed_clause(node),
            "TYPE #{node.id}: BASED_ON '#{ref}' does not resolve to a type " \
            "in schema #{schema.id}; the extensible tree cannot be folded " \
            "(clause #{constructed_clause(node)}); left unchanged"
          )
        end
      end

      def external_type_schema(schema, ref)
        key = ref&.safe_downcase
        return nil unless key

        direct = @schemas.find do |candidate|
          !candidate.equal?(schema) && type_named?(candidate, key)
        end
        return direct if direct

        imported = interface_reference(schema, key)
        return nil unless imported

        target_schema = imported.split(".", 2).first
        @schemas.find do |candidate|
          !candidate.equal?(schema) &&
            candidate.id&.upcase == target_schema
        end
      end

      def type_named?(schema, key)
        return false unless key

        Array(schema.types).any? do |type|
          type.id&.safe_downcase == key
        end
      end

      def report_non_extensible_base(schema, node, base)
        add_error(
          :migration_unsupported_non_extensible_base, schema, node.id,
          constructed_clause(node),
          "TYPE #{node.id}: BASED_ON '#{base.id}' is not EXTENSIBLE; an " \
          "extending #{constructed_kind(node)} may only base on an " \
          "EXTENSIBLE type (clause #{base_clause(node)}); left unchanged"
        )
      end

      def report_invalid_base_kind(schema, node, base)
        add_error(
          :migration_unsupported_invalid_based_on, schema, node.id,
          constructed_clause(node),
          "TYPE #{node.id}: BASED_ON '#{base.id}' names a " \
          "#{constructed_kind(base)} type, not an EXTENSIBLE " \
          "#{constructed_kind(node)} (clause #{base_clause(node)}); " \
          "left unchanged"
        )
      end

      def report_cyclic_extension(schema, node)
        add_error(
          :migration_unsupported_cyclic_extension, schema, node.id,
          constructed_clause(node),
          "TYPE #{node.id}: the BASED_ON extension chain forms a cycle and " \
          "cannot be folded (clause #{constructed_clause(node)}); " \
          "left unchanged"
        )
      end

      def report_blocked_chain(schema, node, base)
        add_error(
          :migration_unsupported_based_on_chain, schema, node.id,
          constructed_clause(node),
          "TYPE #{node.id}: BASED_ON '#{base&.id}' cannot be folded because " \
          "its extension chain is not convertible (clause " \
          "#{constructed_clause(node)}); left unchanged"
        )
      end

      def report_empty_domain(schema, root)
        add_error(
          :migration_unsupported_empty_constructed_type, schema, root.id,
          constructed_clause(root),
          "TYPE #{root.id}: the extensible #{constructed_kind(root)} tree " \
          "has no items after folding (ISO 10303-11:1994 requires a " \
          "non-empty domain; clause #{base_clause(root)}); left unchanged"
        )
      end

      def constructed_clause(node)
        kind = constructed_kind(node)
        if kind == :enumeration
          "8.4.1; Annex G G.2.3"
        else
          "8.4.2; Annex G G.2.4"
        end
      end

      def base_clause(node)
        constructed_kind(node) == :enumeration ? "8.4.1" : "8.4.2"
      end

      # ---- Annex G G.2.5: SUBTYPE_CONSTRAINT -> 1994 ---------------

      def downgrade_subtype_constraints(schema)
        constraints = Array(schema.subtype_constraints)
        return if constraints.empty?

        removed = {}.compare_by_identity
        constraints.each do |constraint|
          entity = find_schema_entity(schema, constraint.applies_to&.id)
          unless entity
            report_missing_constraint_target(schema, constraint)
            next
          end
          downgrade_constraint(schema, entity, constraint)
          removed[constraint] = true
          @changed = true
        end
        return if removed.empty?

        schema.subtype_constraints = constraints.reject { |c| removed[c] }
        remove_declaration_order_ids(schema, removed.keys.map(&:id))
      end

      def find_schema_entity(schema, id)
        return nil unless id

        Array(schema.entities).find { |entity| entity.id&.safe_downcase == id.safe_downcase }
      end

      def report_missing_constraint_target(schema, constraint)
        target = constraint.applies_to&.id
        add_error(
          :migration_unsupported_constraint_target, schema, constraint.id,
          "9.7; Annex G G.2.5",
          "SUBTYPE_CONSTRAINT #{constraint.id}: target entity '#{target}' " \
          "is not declared in schema #{schema.id}; ISO 10303-11:1994 cannot " \
          "attach a supertype constraint to an imported or unresolved " \
          "entity (clause 9.7; Annex G G.2.5); left unchanged"
        )
      end

      def downgrade_constraint(schema, entity, constraint)
        expression = constraint.supertype_expression
        if expression
          rescue_expression_remarks(entity, expression)
          entity.supertype_expression =
            if entity.supertype_expression
              combine_andor(entity.supertype_expression, expression)
            else
              expression
            end
        end
        if constraint.abstract
          entity.abstract = true
          entity.abstract_entity = nil
        end

        rule = nil
        unless Array(constraint.total_over).empty?
          rule = build_total_over_rule(schema, constraint)
          if rule
            schema.rules = [*Array(schema.rules), rule]
            append_declaration_order(schema, rule.id)
          end
        end
        move_constraint_remarks(entity, constraint, rule)
      end

      def combine_andor(left, right)
        Model::SupertypeExpressions::BinarySupertypeExpression.new(
          operator: Model::SupertypeExpressions::BinarySupertypeExpression::ANDOR,
          operand1: left,
          operand2: right,
        )
      end

      # The entity header's inline supertype expression formatting does
      # not emit inline remarks on the last ONEOF operand (the
      # SUBTYPE_CONSTRAINT body emits them after its `;`) nor on binary
      # operands. Move those remarks onto the entity as leading remarks
      # so no source remark is lost when the expression moves inline.
      def rescue_expression_remarks(entity, expression)
        return unless expression.is_a?(Model::ModelElement)

        walk_supertype_expression(expression, false) do |node, rendered_inline|
          remarks = Array(node.untagged_remarks)
          next if remarks.empty?

          keep, lift = remarks.partition do |remark|
            next false unless remark.is_a?(Model::RemarkInfo)

            if node.is_a?(Model::References::SimpleReference)
              rendered_inline && remark.inline?
            else
              remark.leading?
            end
          end
          next if lift.empty?

          node.untagged_remarks = keep
          lifted = lift.map { |remark| lifted_remark(remark) }
          entity.untagged_remarks = [*Array(entity.untagged_remarks), *lifted]
        end
      end

      def walk_supertype_expression(node, rendered_inline, &block)
        yield node, rendered_inline
        case node
        when Model::SupertypeExpressions::OneofSupertypeExpression
          operands = Array(node.operands)
          last = operands.length - 1
          operands.each_with_index do |operand, index|
            inline = index < last &&
              operand.is_a?(Model::References::SimpleReference)
            walk_supertype_expression(operand, inline, &block)
          end
        when Model::SupertypeExpressions::BinarySupertypeExpression
          walk_supertype_expression(node.operand1, false, &block)
          walk_supertype_expression(node.operand2, false, &block)
        end
      end

      def build_total_over_rule(schema, constraint)
        supertype = constraint.applies_to&.id
        targets = Array(constraint.total_over).filter_map(&:id)
        return nil if supertype.nil? || targets.empty?

        base = "total_over_#{constraint.id}"
        used = declaration_names_for(schema)
        rule_id = unique_name(base, used)
        if rule_id != base
          add_warning(
            :migration_warning_rule_renamed, schema, constraint.id,
            "Annex G G.2.5",
            "SUBTYPE_CONSTRAINT #{constraint.id}: the global rule name " \
            "'#{base}' is already declared; using '#{rule_id}' " \
            "(Annex G G.2.5)"
          )
        end
        targets_ref = targets.map do |target|
          "'#{qualified_reference(schema, target)}'"
        end.join(", ")
        variable = "#{supertype.downcase}_i"
        expression = "SIZEOF(QUERY(#{variable} <* #{supertype} | " \
                     "SIZEOF([#{targets_ref}] * TYPEOF(#{variable})) = 0)) = 0"
        source = <<~EXP
          SCHEMA __migration__;
          RULE #{rule_id} FOR (#{supertype});
          WHERE
            wr1 : #{expression};
          END_RULE;
          END_SCHEMA;
        EXP
        Parser.from_exp(source, skip_references: true)
          .schemas.first.rules.first
      end

      def move_constraint_remarks(entity, constraint, rule)
        remarks = Array(constraint.untagged_remarks)
        unless remarks.empty?
          lifted = remarks.map { |remark| lifted_remark(remark) }
          entity.untagged_remarks = [*Array(entity.untagged_remarks), *lifted]
        end
        rescue_constraint_reference_remarks(constraint, rule || entity)
        tagged_items = Array(constraint.remark_items)
        tagged_texts = Array(constraint.remarks)
        if rule
          unless tagged_items.empty?
            rule.remark_items = [*Array(rule.remark_items), *tagged_items]
          end
          unless tagged_texts.empty?
            rule.remarks = [*Array(rule.remarks), *tagged_texts]
          end
        else
          unless tagged_items.empty?
            entity.remark_items = [*Array(entity.remark_items), *tagged_items]
          end
          unless tagged_texts.empty?
            entity.remarks = [*Array(entity.remarks), *tagged_texts]
          end
        end
      end

      def rescue_constraint_reference_remarks(constraint, destination)
        refs = [constraint.applies_to, *Array(constraint.total_over)].compact
        refs.each do |ref|
          next unless ref.is_a?(Model::ModelElement)

          remarks = Array(ref.untagged_remarks)
          next if remarks.empty?

          lifted = remarks.map { |remark| lifted_remark(remark) }
          destination.untagged_remarks =
            [*Array(destination.untagged_remarks), *lifted]
          ref.untagged_remarks = []
        end
      end

      # ---- Nested scopes are not rewritten in place ---------------

      def report_nested_2004_constructs(schema)
        nested_scopes(schema).each do |scope|
          Array(scope.subtype_constraints).each do |constraint|
            add_error(
              :migration_unsupported_nested_scope, schema, constraint.id,
              "9.7; Annex G G.2.5",
              "SUBTYPE_CONSTRAINT #{constraint.id} is declared inside " \
              "#{scope_kind(scope)} #{scope.id}; in-place migration only " \
              "rewrites schema-level declarations (clause 9.7; Annex G " \
              "G.2.5); left unchanged"
            )
          end
          Array(scope.types).each do |type|
            next unless constructed_2004?(type)

            add_error(
              :migration_unsupported_nested_scope, schema, type.id,
              constructed_clause(type),
              "TYPE #{type.id} is declared inside #{scope_kind(scope)} " \
              "#{scope.id}; in-place migration only rewrites schema-level " \
              "declarations (clause #{constructed_clause(type)}); left " \
              "unchanged"
            )
          end
        end
      end

      def nested_scopes(schema)
        scopes = []
        collect_nested_scopes(schema, scopes)
        scopes
      end

      def scope_kind(scope)
        case scope
        when Model::Declarations::Function then "FUNCTION"
        when Model::Declarations::Procedure then "PROCEDURE"
        when Model::Declarations::Rule then "RULE"
        else "SCHEMA"
        end
      end

      # ---- Annex G G.2.6: GENERIC_ENTITY and bare ABSTRACT ----------

      def convert_generic_entities(schema)
        schema.wire_parents(schema.parent)
        nodes = []
        ModelTraversal.each_node(schema, schema.id.to_s) do |node, _key|
          nodes << node if node.is_a?(Model::DataTypes::GenericEntity)
        end
        nodes.each do |node|
          case generic_entity_context(node)
          when :convert
            replacement = generic_replacement(node)
            replace_in_parent(node, replacement)
            @changed = true
          when :attribute
            report_generic_entity_attribute(schema, node)
          else
            report_generic_entity_context(schema, node)
          end
        end
      end

      def generic_entity_context(node)
        current = node.parent
        while current.is_a?(Model::ModelElement)
          case current
          when Model::Declarations::Attribute
            return :attribute
          when Model::Declarations::Parameter, Model::Declarations::Variable,
               Model::Declarations::Function
            return :convert
          when Model::Declarations::Entity, Model::Declarations::Type,
               Model::Declarations::Constant
            return :unsupported
          end
          current = current.parent
        end
        :unsupported
      end

      def report_generic_entity_attribute(schema, node)
        add_error(
          :migration_unsupported_generic_entity_attribute, schema,
          enclosing_declaration_id(node), "Annex G G.2.6; 8.4.2",
          "GENERIC_ENTITY attribute type: ISO 10303-11:1994 conversion " \
          "requires the Annex G G.2.6 redeclaration analysis (migrate a " \
          "common subtype type or synthesize a select); left unchanged"
        )
      end

      def report_generic_entity_context(schema, node)
        add_error(
          :migration_unsupported_generic_entity_context, schema,
          enclosing_declaration_id(node), "Annex G G.2.6; 8.4.2",
          "GENERIC_ENTITY is not part of ISO 10303-11:1994 outside formal " \
          "parameters, local variables and return types (Annex G G.2.6); " \
          "left unchanged"
        )
      end

      def enclosing_declaration_id(node)
        current = node.parent
        while current.is_a?(Model::ModelElement)
          return current.id if declaration_element?(current) && current.id

          current = current.parent
        end
        nil
      end

      def declaration_element?(node)
        node.is_a?(Model::Declarations::Function) ||
          node.is_a?(Model::Declarations::Procedure) ||
          node.is_a?(Model::Declarations::Entity) ||
          node.is_a?(Model::Declarations::Type) ||
          node.is_a?(Model::Declarations::Attribute) ||
          node.is_a?(Model::Declarations::Parameter) ||
          node.is_a?(Model::Declarations::Variable) ||
          node.is_a?(Model::Declarations::Constant)
      end

      def generic_replacement(node)
        replacement = Model::DataTypes::Generic.new(id: node.id)
        replacement.untagged_remarks = Array(node.untagged_remarks).dup if
          Array(node.untagged_remarks).any?
        replacement.remark_items = Array(node.remark_items).dup if
          Array(node.remark_items).any?
        replacement.remarks = Array(node.remarks).dup if
          Array(node.remarks).any?
        replacement
      end

      def replace_in_parent(node, replacement)
        parent = node.parent
        return unless parent.is_a?(Model::ModelElement)

        parent.class.traversal_attributes.each do |attr|
          value = parent.public_send(attr)
          case value
          when Array
            value.each_with_index do |item, index|
              next unless item.equal?(node)

              replacement.parent = parent
              value[index] = replacement
            end
          when Model::ModelElement
            next unless value.equal?(node)

            replacement.parent = parent
            parent.public_send("#{attr}=", replacement)
          end
        end
      end

      def normalize_abstract_entities(schema)
        scope_containers(schema).each do |scope|
          Array(scope.entities).each do |entity|
            next unless entity.abstract_entity

            entity.abstract_entity = nil
            @changed = true
          end
        end
      end

      # ---- shared helpers ------------------------------------------

      def declaration_names_for(schema, scope = nil)
        names = {}
        collect_declaration_names(names, schema)
        collect_declaration_names(names, scope) if scope && !scope.equal?(schema)
        names
      end

      def collect_declaration_names(names, container)
        collections = SCOPED_COLLECTIONS.dup
        if container.is_a?(Model::Declarations::Schema)
          collections << :rules
        end
        collections.each do |collection|
          Array(container.public_send(collection)).each do |declaration|
            id = declaration.id
            names[id.safe_downcase] = true if id
          end
        end
        collect_interface_names(names, container) if
          container.is_a?(Model::Declarations::Schema)
        names
      end

      def collect_interface_names(names, schema)
        Array(schema.interfaces).each do |interface|
          Array(interface.items).each do |item|
            local = item.id || item.ref&.id
            names[local.safe_downcase] = true if local
          end
        end
      end

      def unique_name(base, used)
        candidate = base
        index = 2
        while used[candidate.safe_downcase]
          candidate = "#{base}_#{index}"
          index += 1
          if index > MAX_IDENTIFIER_RETRIES
            raise Error, "cannot generate a unique identifier for #{base}"
          end
        end
        candidate
      end

      def append_declaration_order(scope, id)
        order = Array(scope.declaration_order)
        return if order.empty?

        scope.declaration_order = [*order, id]
      end

      def remove_declaration_order_ids(scope, ids)
        order = Array(scope.declaration_order)
        return if order.empty?

        drop = ids.compact.map(&:safe_downcase)
        scope.declaration_order = order.reject do |id|
          drop.include?(id.safe_downcase)
        end
      end

      def declaration_named?(schema, key)
        return false unless key

        DECLARATION_COLLECTIONS.any? do |collection|
          Array(schema.public_send(collection)).any? do |declaration|
            declaration.id&.safe_downcase == key
          end
        end
      end

      # The TYPEOF/role string reference for +id+ visible in +schema+:
      # local declarations stay unqualified (#125), imports use the
      # defining schema and original resource name, and foreign
      # declarations found in the repository are schema-qualified.
      def qualified_reference(schema, id)
        key = id.safe_downcase
        return id.upcase if declaration_named?(schema, key)

        imported = interface_reference(schema, key)
        return imported if imported

        owner = @schemas.find do |candidate|
          !candidate.equal?(schema) && declaration_named?(candidate, key)
        end
        return "#{owner.id.upcase}.#{id.upcase}" if owner

        id.upcase
      end

      def interface_reference(schema, key)
        Array(schema.interfaces).each do |interface|
          Array(interface.items).each do |item|
            local = item.id || item.ref&.id
            next unless local&.safe_downcase == key

            original = item.ref&.id || local
            schema_id = interface.schema&.id
            return "#{schema_id.upcase}.#{original.upcase}" if schema_id
          end
        end
        nil
      end

      def add_error(id, schema, declaration, clause, message)
        add_diagnostic(id, :error, schema, declaration, clause, message)
      end

      def add_warning(id, schema, declaration, clause, message)
        add_diagnostic(id, :warning, schema, declaration, clause, message)
      end

      def add_diagnostic(id, severity, schema, declaration, clause, message)
        @diagnostics << Diagnostic.new(
          id: id,
          severity: severity,
          schema: schema&.id,
          declaration: declaration,
          clause: clause,
          message: message,
        )
      end
    end
  end
end
