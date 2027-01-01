# frozen_string_literal: true

require "json"

module Expressir
  module Express
    # Semantic equivalence between a short-form EXPRESS repository and
    # its flattened ISO 10303-11:1994 longform (expressir#1087).
    #
    # The checker projects the short-form interface closure onto the
    # longform model independently of {Shtolo}: it resolves interface
    # imports and aliases, applies Annex G.NM.1 name munging, mirrors the
    # G.1.9 prune pass and the G.2 longform rewrites (extensible
    # enumeration/select folding under `extenders: :all`, subtype
    # constraint elimination, GENERIC_ENTITY -> GENERIC, RENAMED ->
    # DERIVE and the G.1.6 dependent-instantiability pair), then compares
    # declaration sets, inheritance, attributes, types, rules, constants
    # and remarks against the longform, independent of declaration
    # ordering and formatting. Differences carry the ISO 10303-11 clause
    # context and a declaration-qualified path.
    class Equivalence
      # Raised for invalid checker inputs (unknown schema, bad options).
      class InputError < StandardError; end

      Difference = Struct.new(:kind, :path, :clause, :message, :expected,
                              :actual, keyword_init: true) do
        def to_h
          {
            "kind" => kind.to_s,
            "path" => path,
            "clause" => clause,
            "message" => message,
            "expected" => expected,
            "actual" => actual,
          }
        end
      end

      Result = Struct.new(:root, :longform_name, :differences,
                          keyword_init: true) do
        def equivalent?
          differences.empty?
        end

        def to_h
          {
            "equivalent" => equivalent?,
            "root" => root,
            "longform_name" => longform_name,
            "differences" => differences.map(&:to_h),
          }
        end

        def report
          lines = []
          if equivalent?
            lines << "Equivalent: short-form #{root} matches longform #{longform_name}"
          else
            lines << "Not equivalent: short-form #{root} vs longform #{longform_name} " \
                     "(#{differences.size} difference#{'s' unless differences.size == 1})"
            differences.each do |difference|
              lines << "  [#{difference.kind}] #{difference.path} (#{difference.clause}): " \
                       "#{difference.message}"
              unless difference.expected.nil?
                lines << "      expected: #{truncate(difference.expected)}"
              end
              unless difference.actual.nil?
                lines << "      actual:   #{truncate(difference.actual)}"
              end
            end
          end
          lines.join("\n")
        end

        private

        def truncate(value)
          text = value.is_a?(String) ? value : JSON.generate(value)
          text.length > 240 ? "#{text[0, 237]}..." : text
        rescue StandardError
          inspected = value.inspect
          inspected.length > 240 ? "#{inspected[0, 237]}..." : inspected
        end
      end

      COLLECTIONS = %i[constants types entities subtype_constraints functions
                       rules procedures].freeze
      SIGNATURE_CACHE_SLOT = :__expressir_equivalence_mappings__
      QUALIFIED = /\A([A-Za-z_][A-Za-z0-9_]*)\.([A-Za-z_][A-Za-z0-9_]*)\z/

      # Presentation metadata and remark collections are compared
      # separately (or not at all for schema-level items).
      SIGNATURE_IGNORE = %w[
        source source_offset source_length parenthesized include_source
        remarks remark_items untagged_remarks base_path file
        declaration_order header abstract_entity declaration_group
      ].freeze
      ENTITY_ATTRIBUTE_KEYS = %w[attributes derived_attributes
                                 inverse_attributes].freeze
      ORDER_INSENSITIVE_KEYS = %w[where_rules unique_rules
                                  informal_propositions].freeze
      REFERENCE_LIST_KEYS = %w[subtype_of applies_to total_over].freeze
      ATTRIBUTE_CLASSES = [
        Model::Declarations::Attribute,
        Model::Declarations::DerivedAttribute,
        Model::Declarations::InverseAttribute,
      ].freeze

      DECL_KIND = {
        Model::Declarations::Constant => :constant,
        Model::Declarations::Type => :type,
        Model::Declarations::Entity => :entity,
        Model::Declarations::SubtypeConstraint => :subtype_constraint,
        Model::Declarations::Function => :function,
        Model::Declarations::Rule => :rule,
        Model::Declarations::Procedure => :procedure,
      }.freeze

      CLAUSES = {
        declaration: "ISO 10303-11:2004 9.3 (schema), Annex G.1.1",
        inheritance: "ISO 10303-11:2004 9.2.1 (entity), Annex G.2.5",
        subtype_constraint: "ISO 10303-11:2004 9.7 (subtype constraints), Annex G.2.5",
        attribute: "ISO 10303-11:2004 9.2.1.4 (attribute declarations), 8.3 (data types)",
        type: "ISO 10303-11:2004 9.1 (type declaration), 8.4 (defined types)",
        rule: "ISO 10303-11:2004 9.6 (rule), 9.2.2.2 (WHERE clause), Annex G.2.5",
        function: "ISO 10303-11:2004 9.5.1 (function)",
        procedure: "ISO 10303-11:2004 9.5.2 (procedure)",
        constant: "ISO 10303-11:2004 9.4 (constant)",
        remarks: "ISO 10303-11:2004 7.1.6 (remarks)",
        interface: "ISO 10303-11:2004 11.2 (interface specification), Annex G.1.2/G.1.3",
      }.freeze

      attr_reader :repository, :root, :longform

      # `repository`  — short-form ExpFile or Repository holding the
      #                 interface closure.
      # `longform`    — the longform Schema (or a one-schema ExpFile /
      #                 Repository). Not mutated.
      # `root`        — short-form root schema (inferred when the
      #                 repository has exactly one schema).
      # `extenders`   — :all (default, the flatten default) or :none.
      # `prune`       — true (default) models the G.1.9 prune pass.
      # `typeof`      — true validates the `--typeof` TYPEOF remarks on
      #                 the longform entities.
      # `ignore_remarks` — true skips declaration remark comparison.
      def initialize(repository, longform, root: nil, extenders: :all,
                     prune: true, typeof: false, ignore_remarks: false)
        @repository = normalize_repository(repository)
        @root = root
        @longform = normalize_longform(longform, @root)
        @root ||= infer_root(@repository)
        @extenders = normalize_extenders(extenders)
        @prune = prune ? true : false
        @typeof = typeof ? true : false
        @ignore_remarks = ignore_remarks ? true : false
      end

      def check
        @issues = []
        @resolvers = {}
        projection = build_expected
        actual = build_actual
        differences = []
        differences.concat(projection[:issues])
        differences.concat(declaration_differences(projection[:declarations],
                                                   actual))
        if @typeof
          differences.concat(typeof_differences(projection[:typeof], actual))
        end
        Result.new(root: @root.id, longform_name: @longform.id,
                   differences: differences)
      end

      def equivalent?
        check.equivalent?
      end

      private

      # ---- inputs ----

      def normalize_repository(repository)
        case repository
        when Model::Repository, Model::ExpFile
          repository
        when Array
          Model::Repository.new(schemas: repository)
        else
          raise InputError,
                "repository must be an ExpFile, Repository or Array of schemas"
        end
      end

      def normalize_longform(longform, root)
        case longform
        when Model::Declarations::Schema
          longform
        when Model::ExpFile, Model::Repository
          schemas = Array(longform.schemas).compact
          raise InputError, "longform input contains no schema" if schemas.empty?
          return schemas.first if schemas.size == 1

          if root
            matching = schemas.find do |schema|
              schema.id.safe_downcase == root.id.safe_downcase
            end
            return matching if matching
          end
          raise InputError,
                "longform input has multiple schemas; provide one schema"
        else
          raise InputError, "longform must be a Schema, ExpFile or Repository"
        end
      end

      def infer_root(repository)
        schemas = Array(repository.schemas).compact
        return schemas.first if schemas.size == 1

        matching = schemas.find do |schema|
          schema.id.safe_downcase == @longform.id.safe_downcase
        end
        return matching if matching

        raise InputError,
              "root schema could not be inferred; pass root: NAME"
      end

      def normalize_extenders(extenders)
        value = extenders.to_s
        return :all if value == "all"
        return :none if value == "none"

        raise InputError, "extenders must be :all or :none"
      end

      # ---- closure and declaration metadata ----

      def setup_closure
        @repo_by_name = {}
        Array(@repository.schemas).compact.each do |schema|
          @repo_by_name[schema.id.safe_downcase] = schema
        end
        @repo_by_name[@root.id.safe_downcase] = @root

        @closure = {}
        queue = [@root]
        until queue.empty?
          schema = queue.shift
          key = schema.id.safe_downcase
          next if @closure.key?(key)

          @closure[key] = schema
          Array(schema.interfaces).each do |iface|
            name = iface_schema_name(iface)
            next unless name

            target = @repo_by_name[name.safe_downcase]
            queue << target if target && !@closure.key?(name.safe_downcase)
          end
        end
        @schemas = [@root, *@closure.values.reject { |schema| schema.equal?(@root) }]

        @decl_meta = {}.compare_by_identity
        @schema_own_by_orig = {}
        @original_entries = Hash.new { |hash, key| hash[key] = [] }
        @schemas.each do |schema|
          own = {}
          schema_declarations(schema).each do |decl|
            next unless decl.id

            orig_key = decl.id.safe_downcase
            if own.key?(orig_key)
              raise InputError,
                    "schema '#{schema.id}' declares '#{decl.id}' more than once"
            end

            meta = { schema: schema, decl: decl, original: decl.id }
            @decl_meta[decl] = meta
            own[orig_key] = meta
          end
          @schema_own_by_orig[schema.id.safe_downcase] = own
        end

        counts = Hash.new(0)
        @schemas.each do |schema|
          schema_declarations(schema).each do |decl|
            counts[decl.id.safe_downcase] += 1 if decl.id
          end
        end
        @owner_by_key = {}
        @decl_meta.each_value do |meta|
          orig_key = meta[:decl].id.safe_downcase
          canonical = if counts[orig_key] > 1
                        "#{meta[:schema].id.safe_downcase}_dot_#{meta[:decl].id}"
                      else
                        meta[:decl].id
                      end
          meta[:canonical] = canonical
          meta[:key] = canonical.safe_downcase
          @owner_by_key[meta[:key]] = meta
          @original_entries[orig_key] << meta
        end
      end

      def schema_declarations(schema)
        COLLECTIONS.flat_map { |name| Array(schema.public_send(name)).compact }
      end

      def iface_schema_name(iface)
        ModelOps.ref_id(iface.schema)
      end

      # ---- interface resolution ----

      def resolver_for(schema)
        @resolvers[schema.id.safe_downcase] ||= build_resolver(schema)
      end

      def build_resolver(schema)
        visible = {}
        own = @schema_own_by_orig[schema.id.safe_downcase] || {}
        own.each { |name, meta| visible[name] = meta }

        Array(schema.interfaces).each do |iface|
          target_name = iface_schema_name(iface)
          unless target_name
            @issues << difference(:unresolved_interface,
                                  "#{schema.id}.interface",
                                  CLAUSES[:interface],
                                  "interface clause names no schema")
            next
          end

          target = @repo_by_name[target_name.safe_downcase] ||
            @closure[target_name.safe_downcase]
          unless target
            @issues << difference(:unresolved_interface,
                                  "#{schema.id}.#{target_name}",
                                  CLAUSES[:interface],
                                  "interface schema '#{target_name}' not found")
            next
          end

          target_own = @schema_own_by_orig[target.id.safe_downcase] || {}
          items = Array(iface.items)
          if items.empty?
            # An omitted item list interfaces every compatible declaration
            # of the target: USE exposes entities and types, REFERENCE the
            # resource declarations (`REFERENCE FROM topology_schema;`).
            target_own.each do |name, meta|
              importable = if iface.kind == Model::Declarations::Interface::USE
                             use_importable?(meta[:decl])
                           else
                             reference_importable?(meta[:decl])
                           end
              visible[name] ||= meta if importable
            end
          else
            items.each do |item|
              ref_name = ModelOps.ref_id(item.ref)
              local = (item.id || ref_name)&.safe_downcase
              next unless local

              meta = ref_name && target_own[ref_name.safe_downcase]
              if meta && item_kind_importable?(iface.kind, meta[:decl])
                visible[local] ||= meta
              elsif !visible.key?(local)
                @issues << difference(
                  :unresolved_interface,
                  "#{schema.id}.#{target_name}.#{ref_name}",
                  CLAUSES[:interface],
                  "interface item '#{ref_name}' not found in schema '#{target_name}'",
                )
              end
            end
          end

          transitive_use_entries(target, {}).each do |name, meta|
            visible[name] ||= meta
          end
        end
        visible
      end

      # USE FROM exposes entities and types only; REFERENCE FROM
      # exposes the five resource kinds.
      def use_importable?(decl)
        decl.is_a?(Model::Declarations::Entity) ||
          decl.is_a?(Model::Declarations::Type)
      end

      def reference_importable?(decl)
        decl.is_a?(Model::Declarations::Constant) ||
          decl.is_a?(Model::Declarations::Entity) ||
          decl.is_a?(Model::Declarations::Function) ||
          decl.is_a?(Model::Declarations::Procedure) ||
          decl.is_a?(Model::Declarations::Type)
      end

      def item_kind_importable?(kind, decl)
        kind == Model::Declarations::Interface::REFERENCE ? reference_importable?(decl) : use_importable?(decl)
      end

      # Implicit interfacing through a schema's USE clauses: items of the
      # USE interfaces (explicit list or all entities/types) plus their
      # transitive USE visibility.
      def transitive_use_entries(schema, visited)
        result = {}
        key = schema.id.safe_downcase
        return result if visited[key]

        visited = visited.merge(key => true)
        Array(schema.interfaces).each do |iface|
          next unless iface.kind == Model::Declarations::Interface::USE

          target_name = iface_schema_name(iface)
          target = target_name && (@repo_by_name[target_name.safe_downcase] ||
            @closure[target_name.safe_downcase])
          next unless target

          target_own = @schema_own_by_orig[target.id.safe_downcase] || {}
          items = Array(iface.items)
          if items.empty?
            target_own.each do |name, meta|
              result[name] ||= meta if use_importable?(meta[:decl])
            end
          else
            items.each do |item|
              ref_name = ModelOps.ref_id(item.ref)
              next unless ref_name

              meta = target_own[ref_name.safe_downcase]
              next unless meta && use_importable?(meta[:decl])

              local = (item.id || ref_name).safe_downcase
              result[local] ||= meta
            end
          end
          transitive_use_entries(target, visited).each do |name, meta|
            result[name] ||= meta
          end
        end
        result
      end

      # A short-form reference resolves in its own schema scope first
      # (local declarations, then interfaces), with G.1.7 implicit
      # interfacing falling back to a unique declaration of that name in
      # the closure.
      def resolve_global(name_key)
        entries = @original_entries[name_key]
        entries && entries.size == 1 ? entries.first : nil
      end

      def resolve_in_scope(visible, name_key)
        visible[name_key] || resolve_global(name_key)
      end

      # ---- expected longform projection ----

      def build_expected
        setup_closure
        working = build_working_schema
        apply_prune!(working) if @prune
        apply_stage2!(working)
        {
          declarations: expected_entries(working),
          typeof: @typeof ? compute_typeof_remarks(working) : {},
          issues: @issues,
          schema: working,
        }
      end

      def build_working_schema
        declarations = []
        @schemas.each do |schema|
          visible = resolver_for(schema)
          schema_declarations(schema).each do |decl|
            meta = @decl_meta[decl]
            copy = ModelOps.deep_copy(decl)
            copy.id = meta[:canonical] if copy.is_a?(Model::ModelElement) &&
              copy.class.attributes.key?(:id)
            reference = lambda do |id|
              entry = visible[id.safe_downcase] || resolve_global(id.safe_downcase)
              entry ? entry[:canonical] : nil
            end
            string = lambda do |value|
              rewrite_expected_string(value, schema, visible)
            end
            ModelOps.rewrite_references!(copy, reference: reference,
                                               string: string)
            declarations << copy
          end
        end

        working = Model::Declarations::Schema.new(
          id: @longform.id,
          constants: declarations.grep(Model::Declarations::Constant),
          types: declarations.grep(Model::Declarations::Type),
          entities: declarations.grep(Model::Declarations::Entity),
          subtype_constraints: declarations.grep(Model::Declarations::SubtypeConstraint),
          functions: declarations.grep(Model::Declarations::Function),
          rules: declarations.grep(Model::Declarations::Rule),
          procedures: declarations.grep(Model::Declarations::Procedure),
        )
        add_dependent_declarations!(working)
        working
      end

      # G.NM.2: a qualified string literal whose head names a schema
      # in the closure moves to the longform schema name (the rest of
      # the string is kept as written, mirroring SHTOLO's
      # rewrite_qualified_strings!).
      def rewrite_expected_string(value, _schema, _visible)
        raw = value.to_s
        match = /\A([A-Za-z_][A-Za-z0-9_]*)\./.match(raw)
        return nil unless match
        return nil unless @closure.key?(match[1].safe_downcase)

        "#{@longform.id.upcase}#{raw[match[1].length..]}"
      end

      def reference_entities_for_dependent
        list = []
        @schemas.each do |schema|
          Array(schema.interfaces).each do |iface|
            next unless iface.kind == Model::Declarations::Interface::REFERENCE

            target_name = iface_schema_name(iface)
            target = target_name && (@repo_by_name[target_name.safe_downcase] ||
              @closure[target_name.safe_downcase])
            next unless target

            target_own = @schema_own_by_orig[target.id.safe_downcase] || {}
            Array(iface.items).each do |item|
              original = ModelOps.ref_id(item.ref)
              next unless original

              meta = target_own[original.safe_downcase]
              next unless meta && meta[:decl].is_a?(Model::Declarations::Entity)

              list << meta[:key]
            end
          end
        end
        list
      end

      def add_dependent_declarations!(working)
        entities = reference_entities_for_dependent
        return if entities.empty?

        src = Shtolo.dependent_template_src(entities)
        snippet = Expressir::Express::Parser.from_exp(src,
                                                      skip_references: true)
        rule = snippet.schemas.first.rules.first
        fn = snippet.schemas.first.functions.first
        working.rules = Array(working.rules) + [rule]
        working.functions = Array(working.functions) + [fn]
      end

      # ---- Annex G.1.9 prune pass (expected longform model) ----

      def apply_prune!(schema)
        visible = {}
        schema_declarations(schema).each do |decl|
          visible[decl.id.safe_downcase] = true if decl.id
        end

        schema.rules = Array(schema.rules).reject do |rule|
          Array(rule.applies_to).any? do |ref|
            id = ModelOps.ref_id(ref)
            id && !visible.key?(id.safe_downcase)
          end
        end

        Array(schema.types).each do |type|
          next unless type.underlying_type.is_a?(Model::DataTypes::Select)

          items = Array(type.underlying_type.items)
          kept = items.select do |item|
            id = ModelOps.ref_id(item)
            id.nil? || visible.key?(id.safe_downcase)
          end
          type.underlying_type.items = kept unless kept.empty? && items.empty?
          type.underlying_type = nil if kept.empty? && !items.empty?
        end
        schema.types = Array(schema.types).reject { |type| type.underlying_type.nil? }

        prune_uncalled_invocables!(schema)

        prune_supertype_expressions!(schema, visible)
      end

      # The G.1.9 call-graph fixpoint: an invocable (function or
      # procedure) survives when any surviving declaration references
      # it; declarations dropped in an earlier round stop contributing,
      # while a self- or mutually-recursive cycle keeps its members
      # (every member is called by another surviving member). Built as a
      # reference graph in one tree walk instead of rescanning the
      # schema per round.
      def prune_uncalled_invocables!(schema)
        functions = Array(schema.functions)
        procedures = Array(schema.procedures)
        return if functions.empty? && procedures.empty?

        invocable = {}
        (functions + procedures).each do |decl|
          invocable[decl.id.safe_downcase] = true
        end
        edges = {}
        stable_callers = []
        schema_declarations(schema).each do |decl|
          next unless decl.id

          caller_id = decl.id.safe_downcase
          stable_callers << caller_id unless invocable.key?(caller_id)
          refs = []
          ModelOps.each_node(decl) do |node|
            id = case node
                 when Model::Expressions::FunctionCall
                   ModelOps.ref_id(node.function)
                 when Model::Statements::ProcedureCall
                   ModelOps.ref_id(node.procedure)
                 when Model::References::SimpleReference
                   node.id
                 end
            refs << id.safe_downcase if id
          end
          edges[caller_id] = refs.uniq.select { |id| invocable.key?(id) }
        end

        alive = invocable.dup
        loop do
          referenced = {}
          stable_callers.each do |caller_id|
            edges[caller_id].each { |edge| referenced[edge] = true }
          end
          alive.each_key do |caller_id|
            edges[caller_id].each { |edge| referenced[edge] = true }
          end
          dropped = alive.keys.reject { |id| referenced[id] }
          break if dropped.empty?

          dropped.each { |id| alive.delete(id) }
        end

        schema.functions = functions.select do |decl|
          alive[decl.id.safe_downcase]
        end
        schema.procedures = procedures.select do |decl|
          alive[decl.id.safe_downcase]
        end
      end

      def prune_supertype_expressions!(schema, visible)
        keep = []
        Array(schema.subtype_constraints).each do |constraint|
          expr = constraint.supertype_expression
          if expr.nil?
            keep << constraint
            next
          end
          reduced = reduce_supertype_expression(expr, visible)
          next if reduced.nil?

          constraint.supertype_expression = reduced
          keep << constraint
        end
        schema.subtype_constraints = keep
      end

      def reduce_supertype_expression(expr, visible)
        case expr
        when Model::SupertypeExpressions::OneofSupertypeExpression
          reduced = Array(expr.operands).filter_map do |operand|
            reduce_supertype_expression(operand, visible)
          end
          return nil if reduced.empty?
          return reduced.first if reduced.one?

          copy = ModelOps.deep_copy(expr)
          copy.operands = reduced
          copy
        when Model::SupertypeExpressions::BinarySupertypeExpression
          left = reduce_supertype_expression(expr.operand1, visible)
          right = reduce_supertype_expression(expr.operand2, visible)
          return right if left.nil?
          return left if right.nil?

          copy = ModelOps.deep_copy(expr)
          copy.operand1 = left
          copy.operand2 = right
          copy
        when Model::References::SimpleReference
          id = expr.id
          return nil if id && !visible.key?(id.safe_downcase)

          expr
        else
          expr
        end
      end

      # ---- Annex G.2 longform rewrites (expected longform model) ----

      def apply_stage2!(schema)
        if @extenders == :all
          fold_extensible_enumerations!(schema)
          fold_extensible_selects!(schema)
        end
        eliminate_subtype_constraints!(schema)
        convert_abstract_entities!(schema)
        convert_generic_entities!(schema)
        convert_renamed_attributes!(schema)
        schema
      end

      def fold_extensible_enumerations!(schema)
        bases = Array(schema.types).select do |type|
          type.underlying_type.is_a?(Model::DataTypes::Enumeration) &&
            type.underlying_type.extensible
        end
        bases.each do |base|
          enum = base.underlying_type
          extensions = Array(schema.types).select do |type|
            type.underlying_type.is_a?(Model::DataTypes::Enumeration) &&
              !type.underlying_type.extensible &&
              based_on_matches?(type.underlying_type.based_on, base.id)
          end
          merged = Array(enum.items).map(&:id) +
            extensions.flat_map do |ext|
              Array(ext.underlying_type.items).map(&:id)
            end
          enum.items = merged.uniq.map do |id|
            Model::DataTypes::EnumerationItem.new(id: id)
          end
          enum.extensible = false
          enum.based_on = nil

          extensions.each do |ext|
            ext_items = Array(ext.underlying_type.items).map(&:id)
            exclusions = merged - ext_items
            ext.underlying_type = Model::DataTypes::Enumeration.new(
              items: enum.items,
            )
            ext.where_rules = exclusions.each_with_index.map do |item, index|
              Model::Declarations::WhereRule.new(
                id: "wr#{index + 1}",
                expression: parse_expression("SELF <> #{item};"),
              )
            end
          end
        end
      end

      def fold_extensible_selects!(schema)
        select_types = Array(schema.types).select do |type|
          type.underlying_type.is_a?(Model::DataTypes::Select)
        end
        select_types.select do |type|
          sel_pending?(type.underlying_type)
        end.each do |base|
          fold_select_node(schema, select_types, base)
        end
      end

      def sel_pending?(sel)
        sel.extensible || !sel.based_on.nil?
      end

      def based_on_matches?(based_on, id)
        return false if based_on.nil? || id.nil?

        ModelOps.ref_id(based_on)&.safe_downcase == id.safe_downcase
      end

      def fold_select_node(schema, select_types, base_type)
        sel = base_type.underlying_type
        return unless sel_pending?(sel)

        if sel.generic_entity && sel.based_on.nil?
          sel.items = Array(schema.entities).map do |entity|
            Model::References::SimpleReference.new(id: entity.id)
          end
          return
        end

        own_items = Array(sel.items)
        inherited = []
        if sel.based_on
          base_name = ModelOps.ref_id(sel.based_on)
          base_ty = select_types.find do |type|
            type.id&.safe_downcase == base_name&.safe_downcase
          end
          fold_select_node(schema, select_types, base_ty) if base_ty && sel_pending?(base_ty.underlying_type)
          inherited = base_ty ? Array(base_ty.underlying_type.items) : []
        end

        extenders = select_types.select do |type|
          !type.equal?(base_type) &&
            based_on_matches?(type.underlying_type.based_on, base_type.id)
        end

        merged = inherited + own_items +
          extenders.flat_map { |type| Array(type.underlying_type.items) }
        seen = {}
        uniq = merged.select do |item|
          key = ModelOps.ref_id(item)&.safe_downcase
          next false if key.nil? || key.empty? || seen.key?(key)

          seen[key] = true
        end
        had_based_on = !sel.based_on.nil?
        sel.items = uniq
        sel.extensible = false
        sel.based_on = nil
        sel.generic_entity = false if had_based_on

        extenders.each do |type|
          ext_sel = type.underlying_type
          keep = Array(ext_sel.items).map { |item| ModelOps.ref_id(item)&.upcase }
          base_ref = "#{@longform.id.upcase}.#{base_type.id.upcase}"
          type.underlying_type = Model::DataTypes::Select.new(
            items: uniq.map do |item|
              Model::References::SimpleReference.new(id: ModelOps.ref_id(item))
            end,
          )
          exclusions = uniq.reject do |item|
            keep.include?(ModelOps.ref_id(item)&.upcase)
          end
          type.where_rules = exclusions.each_with_index.map do |item, index|
            Model::Declarations::WhereRule.new(
              id: "wr#{index + 1}",
              expression: parse_expression(
                "NOT ('#{base_ref}.#{ModelOps.ref_id(item).upcase}' IN TYPEOF(SELF));",
              ),
            )
          end
        end
      end

      def eliminate_subtype_constraints!(schema)
        Array(schema.subtype_constraints).each do |constraint|
          entity_name = ModelOps.ref_id(constraint.applies_to)
          next unless entity_name

          entity = Array(schema.entities).find do |candidate|
            candidate.id&.safe_downcase == entity_name.safe_downcase
          end
          next unless entity

          if constraint.supertype_expression
            expr = constraint.supertype_expression
            entity.supertype_expression = if entity.supertype_expression
                                            combine_andor(entity.supertype_expression,
                                                          expr)
                                          else
                                            expr
                                          end
          end
          entity.abstract = true if constraint.abstract
          targets = Array(constraint.total_over)
          next if targets.empty?

          rule_name = "total_over_#{constraint.id}"
          first_target = ModelOps.ref_id(targets.first).upcase
          rule = parse_total_over_rule(rule_name, entity_name, first_target)
          schema.rules = Array(schema.rules) + [rule]
        end
        schema.subtype_constraints = []
      end

      def combine_andor(left, right)
        Model::SupertypeExpressions::BinarySupertypeExpression.new(
          operator: Model::SupertypeExpressions::BinarySupertypeExpression::ANDOR,
          operand1: left,
          operand2: right,
        )
      end

      def parse_total_over_rule(rule_name, supertype, target)
        src = <<~EXP
          SCHEMA __to__;
          RULE #{rule_name} FOR (#{supertype.upcase});
          WHERE
            wr1: SIZEOF(QUERY(#{supertype.downcase}_i <* #{supertype} |
              SIZEOF(['#{@longform.id.upcase}.#{target}'] * TYPEOF(#{supertype.downcase}_i)) = 0)) = 0;
          END_RULE;
          END_SCHEMA;
        EXP
        rule = Expressir::Express::Parser.from_exp(src, skip_references: true)
          .schemas.first.rules.first
        rule.id = rule_name
        rule
      end

      def convert_abstract_entities!(schema)
        Array(schema.entities).each do |entity|
          next unless entity.abstract

          entity.abstract_entity = nil
        end
      end

      def convert_generic_entities!(schema)
        ModelOps.each_node(schema) do |node|
          next unless node.is_a?(Model::DataTypes::GenericEntity)

          ModelOps.replace_in_parent(node, Model::DataTypes::Generic.new)
        end
      end

      def convert_renamed_attributes!(schema)
        Array(schema.entities).each do |entity|
          attrs = Array(entity.attributes)
          attrs.each_with_index do |attr, index|
            next unless ATTRIBUTE_CLASSES.any? { |klass| attr.is_a?(klass) }
            next unless attr.supertype_attribute
            # A DERIVED redeclaration already carries its own expression;
            # only a renamed EXPLICIT attribute becomes `SELF\super.attr`.
            next if attr.kind == Model::Declarations::Attribute::DERIVED ||
              attr.expression

            old_name, supertype = supertype_target(attr.supertype_attribute)
            expression = parse_expression("SELF\\#{supertype}.#{old_name}")
            entity.attributes[index] = Model::Declarations::DerivedAttribute.new(
              id: attr.id || old_name,
              type: attr.type,
              expression: expression,
            )
          end
        end
      end

      def supertype_target(ref)
        unless ref.is_a?(Model::References::AttributeReference)
          return [ModelOps.ref_id(ref), nil]
        end

        group = ref.ref
        entity = group.is_a?(Model::References::GroupReference) ? ModelOps.ref_id(group.entity) : nil
        [ModelOps.ref_id(ref.attribute), entity]
      end

      def parse_expression(src)
        snippet = "SCHEMA __x__; ENTITY __e__; WHERE w1 : #{src.chomp(';')}; END_ENTITY; END_SCHEMA;"
        parsed = Expressir::Express::Parser.from_exp(snippet,
                                                     skip_references: true)
        parsed.schemas.first.entities.first.where_rules.first.expression
      end

      # ---- TYPEOF remarks ----

      def compute_typeof_remarks(schema)
        by_name = Array(schema.entities).to_h do |entity|
          [entity.id.safe_downcase, entity]
        end
        selects = Array(schema.types).select do |type|
          type.underlying_type.is_a?(Model::DataTypes::Select)
        end
        Array(schema.entities).to_h do |entity|
          chain = supertype_chain(entity, by_name)
          members = select_closure(chain, selects)
          names = (chain + members).map do |decl|
            "#{schema.id}.#{decl.id}".upcase
          end
          [entity.id.safe_downcase,
           "TYPEOF => (#{names.map { |name| "'#{name}'" }.join(', ')})"]
        end
      end

      def supertype_chain(entity, by_name)
        chain = []
        seen = {}
        walk = lambda do |current|
          key = current.id.downcase
          return if seen.key?(key)

          seen[key] = true
          Array(current.subtype_of).each do |ref|
            sup = by_name[ModelOps.ref_id(ref)&.downcase]
            walk.call(sup) if sup
          end
          chain << current
        end
        walk.call(entity)
        chain
      end

      def select_closure(chain, selects)
        member_names = {}
        chain.each { |decl| member_names[decl.id.downcase] = true }
        selected = []
        loop do
          grew = false
          selects.each do |select|
            next if selected.include?(select)

            items = Array(select.underlying_type.items).map do |item|
              ModelOps.ref_id(item)&.downcase
            end
            admitted = items.any? do |item|
              member_names.key?(item) ||
                selected.any? { |sel| sel.id.downcase == item }
            end
            next unless admitted

            selected << select
            member_names[select.id.downcase] = true
            grew = true
          end
          break unless grew
        end
        selected
      end

      # ---- actual longform ----

      def build_actual
        entries = {}
        schema_declarations(@longform).each do |decl|
          next unless decl.id

          key = decl.id.safe_downcase
          entries[key] = {
            name: decl.id,
            kind: declaration_kind(decl),
            node: decl,
          }
        end
        entries
      end

      def expected_entries(schema)
        entries = {}
        schema_declarations(schema).each do |decl|
          next unless decl.id

          key = decl.id.safe_downcase
          entries[key] = {
            name: decl.id,
            kind: declaration_kind(decl),
            node: decl,
          }
        end
        entries
      end

      def declaration_kind(decl)
        DECL_KIND.fetch(decl.class) do
          raise InputError, "unsupported declaration class #{decl.class}"
        end
      end

      # ---- comparison ----

      def declaration_differences(expected, actual)
        differences = []
        (expected.keys - actual.keys).sort.each do |key|
          meta = expected[key]
          differences << Difference.new(
            kind: :missing_declaration,
            path: "#{@longform.id}.#{key}",
            clause: CLAUSES[:declaration],
            message: "longform is missing #{meta[:kind]} '#{meta[:name]}'",
            expected: meta[:kind].to_s,
            actual: nil,
          )
        end
        (actual.keys - expected.keys).sort.each do |key|
          meta = actual[key]
          differences << Difference.new(
            kind: :unexpected_declaration,
            path: "#{@longform.id}.#{key}",
            clause: CLAUSES[:declaration],
            message: "longform has unexpected #{meta[:kind]} '#{meta[:name]}'",
            expected: nil,
            actual: meta[:kind].to_s,
          )
        end
        (expected.keys & actual.keys).sort.each do |key|
          exp = expected[key]
          act = actual[key]
          if exp[:kind] != act[:kind]
            differences << Difference.new(
              kind: :declaration_kind_difference,
              path: "#{@longform.id}.#{key}",
              clause: CLAUSES[:declaration],
              message: "#{exp[:name]}: expected #{exp[:kind]}, got #{act[:kind]}",
              expected: exp[:kind].to_s,
              actual: act[:kind].to_s,
            )
            next
          end
          exp_data = canonical_node(exp[:node])
          act_data = canonical_node(act[:node])
          differences.concat(
            diff_canonical(exp_data, act_data, "#{@longform.id}.#{key}",
                           exp[:kind], exp[:name], []),
          )
        end
        differences
      end

      def diff_canonical(expected, actual, path, decl_kind, decl_name,
                         field_path)
        return [] if expected == actual

        if expected.is_a?(Hash) && actual.is_a?(Hash)
          diffs = []
          (expected.keys | actual.keys).sort.each do |key|
            next_path = "#{path}.#{key}"
            next_fields = [*field_path, key]
            if !actual.key?(key)
              diffs << field_difference(
                decl_kind, decl_name, next_path, next_fields,
                "missing field '#{key}'", expected[key], nil
              )
            elsif !expected.key?(key)
              diffs << field_difference(
                decl_kind, decl_name, next_path, next_fields,
                "unexpected field '#{key}'", nil, actual[key]
              )
            else
              diffs.concat(diff_canonical(expected[key], actual[key],
                                          next_path, decl_kind, decl_name,
                                          next_fields))
            end
          end
          return diffs
        end

        if expected.is_a?(Array) && actual.is_a?(Array)
          diffs = []
          limit = [expected.size, actual.size].max
          (0...limit).each do |index|
            next_path = "#{path}[#{index}]"
            next_fields = [*field_path, "[#{index}]"]
            if index >= actual.size
              diffs << field_difference(
                decl_kind, decl_name, next_path, next_fields,
                "missing list item at index #{index}",
                expected[index], nil
              )
            elsif index >= expected.size
              diffs << field_difference(
                decl_kind, decl_name, next_path, next_fields,
                "unexpected list item at index #{index}",
                nil, actual[index]
              )
            else
              diffs.concat(diff_canonical(expected[index], actual[index],
                                          next_path, decl_kind, decl_name,
                                          next_fields))
            end
          end
          return diffs
        end

        [field_difference(decl_kind, decl_name, path, field_path,
                          "expected #{describe_value(expected)}, got #{describe_value(actual)}",
                          expected, actual)]
      end

      def field_difference(decl_kind, decl_name, path, field_path, detail,
                           expected, actual)
        kind, clause_key = classify_field(decl_kind, field_path)
        Difference.new(
          kind: kind,
          path: path,
          clause: CLAUSES.fetch(clause_key, CLAUSES[:declaration]),
          message: "#{decl_kind} '#{decl_name}' #{field_label(field_path)}: #{detail}",
          expected: expected,
          actual: actual,
        )
      end

      def field_label(field_path)
        return "root" if field_path.empty?

        field_path.join(".")
      end

      def classify_field(decl_kind, field_path)
        top = field_path.first.to_s
        if top == "__remarks__" || top.end_with?("remarks") ||
            top == "remark_items"
          return %i[remarks_difference remarks]
        end

        case decl_kind
        when :entity
          return %i[inheritance_difference inheritance] if %w[subtype_of supertype_expression abstract].include?(top)
          return %i[attribute_difference attribute] if top == "attributes"
          return %i[rule_difference rule] if %w[where_rules unique_rules].include?(top)
        when :type
          return %i[type_difference type] if top == "underlying_type"
          return %i[rule_difference rule] if %w[where_rules].include?(top)
        when :rule
          return %i[rule_difference rule] if %w[where_rules applies_to].include?(top)
        when :subtype_constraint
          return %i[subtype_constraint_difference subtype_constraint]
        end
        clause_key = CLAUSES.key?(decl_kind) ? decl_kind : :declaration
        [:"#{decl_kind}_difference", clause_key]
      end

      def describe_value(value)
        case value
        when nil then "nothing"
        when Array then "a #{value.size}-item list"
        when Hash then "a #{value.size}-field record"
        else value.inspect
        end
      end

      def typeof_differences(expected_remarks, actual)
        differences = []
        expected_remarks.each do |key, expected_text|
          meta = actual[key]
          next unless meta

          texts = typeof_texts(meta[:node])
          next if texts.include?(expected_text)

          differences << Difference.new(
            kind: :typeof_remark_difference,
            path: "#{@longform.id}.#{key}.remarks",
            clause: CLAUSES[:remarks],
            message: "entity '#{meta[:name]}': TYPEOF remark differs",
            expected: expected_text,
            actual: texts,
          )
        end
        differences
      end

      def typeof_texts(node)
        texts = []
        if node.class.attributes.key?(:remarks)
          texts.concat(Array(node.remarks))
        end
        Array(node.untagged_remarks).each { |remark| texts << remark.text }
        texts.compact.map { |text| normalize_remark(text) }
          .select { |text| text.start_with?("TYPEOF =>") }
      end

      def difference(kind, path, clause, message)
        Difference.new(kind: kind, path: path, clause: clause,
                       message: message, expected: nil, actual: nil)
      end

      # ---- canonical form ----

      def canonical_node(node)
        case node
        when Model::References::SimpleReference
          return node.id&.safe_downcase
        when Model::Literals::String
          return canonical_literal_value(node.value)
        when Model::Literals::Logical
          return node.value
        end

        out = { "_class" => node.class.name }
        if node.is_a?(Model::Declarations::Entity)
          out["attributes"] = entity_attributes(node)
        end
        mapping_attributes(node.class).each do |key, attr|
          next if key == "_class"
          next if node.is_a?(Model::Declarations::Entity) &&
            ENTITY_ATTRIBUTE_KEYS.include?(key)
          next if key == "kind" && ATTRIBUTE_CLASSES.any? { |klass| node.is_a?(klass) }
          next if @extenders == :all && key == "based_on" &&
            (node.is_a?(Model::DataTypes::Enumeration) ||
             node.is_a?(Model::DataTypes::Select))
          next if key == "generic_entity" &&
            node.is_a?(Model::DataTypes::Select) && !node.extensible

          value = node.public_send(attr)
          next if value.nil? || value == false

          converted = if key == "supertype_expression"
                        canonical_supertype_expression(value)
                      elsif key == "id" && value.is_a?(String)
                        value.safe_downcase
                      else
                        canonical_value(value, key)
                      end
          next if converted.nil?
          next if converted.is_a?(Array) && converted.empty?
          next if converted.is_a?(Hash) && converted.empty?

          if converted.is_a?(Array) &&
              (ORDER_INSENSITIVE_KEYS.include?(key) ||
               REFERENCE_LIST_KEYS.include?(key) ||
               # A SELECT is a set of named types: its item order is not
               # semantic (an ENUMERATION's order is, so it is kept).
               (key == "items" &&
                node.is_a?(Model::DataTypes::Select)))
            converted = converted.sort_by { |item| JSON.generate(item) }
          end
          out[key] = converted
        end

        remarks = canonical_remarks(node)
        out["__remarks__"] = remarks if remarks
        out
      end

      def canonical_value(value, key)
        case value
        when Model::References::SimpleReference
          value.id&.safe_downcase
        when Model::Literals::String
          canonical_literal_value(value.value)
        when Model::Literals::Logical
          value.value
        when Model::ModelElement
          canonical_node(value)
        when Array, Lutaml::Model::Collection
          value.filter_map { |item| canonical_value(item, key) }
        else
          value
        end
      end

      def entity_attributes(entity)
        all = []
        seen = {}.compare_by_identity
        [Array(entity.attributes), Array(entity.derived_attributes),
         Array(entity.inverse_attributes)].each do |list|
          list.each do |attr|
            next if seen[attr]

            seen[attr] = true
            all << attr
          end
        end
        explicit = []
        derived = []
        inverse = []
        all.each do |attr|
          case attr
          when Model::Declarations::DerivedAttribute
            derived << attr
          when Model::Declarations::InverseAttribute
            inverse << attr
          else
            explicit << attr
          end
        end
        result = {}
        unless explicit.empty?
          result["explicit"] = explicit.map { |attr| canonical_node(attr) }
        end
        unless derived.empty?
          result["derived"] = derived.map { |attr| canonical_node(attr) }
            .sort_by { |item| JSON.generate(item) }
        end
        unless inverse.empty?
          result["inverse"] = inverse.map { |attr| canonical_node(attr) }
            .sort_by { |item| JSON.generate(item) }
        end
        result
      end

      def canonical_supertype_expression(expr)
        case expr
        when Model::SupertypeExpressions::BinarySupertypeExpression
          op = expr.operator
          operands = flatten_supertype_operands(expr, op)
          {
            "operator" => op,
            "operands" => operands.sort_by { |operand| JSON.generate(operand) },
          }
        when Model::SupertypeExpressions::OneofSupertypeExpression
          operands = Array(expr.operands).map do |operand|
            canonical_supertype_expression(operand)
          end.sort_by { |operand| JSON.generate(operand) }
          if operands.size == 1
            operands.first
          else
            { "operator" => "ONEOF", "operands" => operands }
          end
        when Model::References::SimpleReference
          { "ref" => expr.id&.safe_downcase }
        when Model::ModelElement
          canonical_node(expr)
        else
          expr
        end
      end

      def flatten_supertype_operands(expr, operator)
        result = []
        [expr.operand1, expr.operand2].each do |side|
          if side.is_a?(Model::SupertypeExpressions::BinarySupertypeExpression) &&
              side.operator == operator
            result.concat(flatten_supertype_operands(side, operator))
          else
            result << canonical_supertype_expression(side)
          end
        end
        result
      end

      # A schema-qualified identifier chain whose head names a schema in
      # the closure (or the longform itself) is an EXPRESS name, not
      # arbitrary text: EXPRESS identifiers are case-insensitive, so the
      # chain compares case-insensitively. Other string literals keep
      # their exact value.
      def canonical_literal_value(value)
        return value unless value.is_a?(String)

        match = /\A([A-Za-z_][A-Za-z0-9_]*)((?:\.[A-Za-z_][A-Za-z0-9_]*)+)(\.?)\z/.match(value)
        return value unless match

        head = match[1].safe_downcase
        return value unless @closure.key?(head) ||
          head == @longform.id.safe_downcase

        value.safe_downcase
      end

      # Remarks compare by textual content at their owning node. Storage
      # shape (legacy `remarks`, untagged RemarkInfo, tagged RemarkItem
      # id/grouping) and the remark block's indentation are formatting:
      # the formatter re-indents remark blocks and a reparse may split
      # one multi-line RemarkItem into per-line items with different tag
      # attachment, while the text belonging to the declaration is
      # unchanged.
      def canonical_remarks(node)
        return nil if @ignore_remarks

        texts = []
        if node.class.attributes.key?(:remarks)
          texts.concat(Array(node.remarks))
        end
        Array(node.untagged_remarks).each { |remark| texts << remark.text }
        if node.class.attributes.key?(:remark_items)
          Array(node.remark_items).each do |item|
            texts.concat(Array(item.remarks))
          end
        end
        texts = texts.compact.map { |text| normalize_remark(text) }
          .reject(&:empty?)
          .reject { |text| text.start_with?("TYPEOF =>") }
          .sort
        texts.empty? ? nil : { "remarks" => texts }
      end

      def normalize_remark(text)
        lines = text.to_s.gsub("\r\n", "\n").split("\n", -1).map(&:strip)
        lines.shift while lines.first == ""
        lines.pop while lines.last == ""
        lines.join("\n")
      end

      def mapping_attributes(klass)
        cache = Expressir::Context.local(SIGNATURE_CACHE_SLOT) { {} }
        cache[klass] ||= klass.mappings_for(:hash).mappings.filter_map do |rule|
          next unless rule.serialize?

          key = rule.name.to_s
          next if SIGNATURE_IGNORE.include?(key)

          [key, rule.to].freeze
        end.freeze
      end
    end
  end
end
