# frozen_string_literal: true

module Expressir
  module Interop
    module Expressg
      # Walks one EXPRESS schema and builds the EXPRESS-G logical graph:
      # definition symbols (entities, types, subtype constraints), the
      # simple data type and inter-schema reference symbols they need,
      # and the Annex D relationship lines. No positions, no DIM bytes:
      # EntityLevel serializes every record, Pages selects and links
      # records per page.
      class EntityGraph
        include ModelSupport

        NodeRecord = Struct.new(:key, :kind, :id, :content, :shape, :stroke,
                                :bars, :frame, :divider, :metadata,
                                keyword_init: true)
        EdgeRecord = Struct.new(:id, :key, :source_key, :target_key, :style,
                                :line, :ends, :labels, :metadata,
                                keyword_init: true)

        SIMPLE_ORDER = %w[
          BINARY BOOLEAN GENERIC GENERIC_ENTITY INTEGER LOGICAL NUMBER REAL
          STRING
        ].freeze

        attr_reader :schema, :repository, :nodes, :edges, :nodes_by_key,
                    :edges_by_key, :definition_keys

        def initialize(schema, repository: nil)
          @schema = schema
          @repository = repository || schema_container(schema)
          @nodes = []
          @edges = []
          @nodes_by_key = {}
          @edges_by_key = {}
          @definition_keys = []
          @local_keys = {}
          @direct_inverses = Hash.new { |hash, key| hash[key] = [] }
          @branch_groups = {}
          @entity_rule_ids = rule_constrained_entity_ids(schema)
          @direct_inverse_ids = []

          build
        end

        # The logical key (`entity:<id>`, `type:<id>`, `sc:<id>`) of a
        # schema-local definition id, or nil.
        def definition_key(id)
          @local_keys[id.to_s.downcase]
        end

        # Canonical key of an inter-schema reference symbol.
        def self.xref_key(schema_name, definition_name)
          "xref:#{schema_name.to_s.downcase}.#{definition_name.to_s.downcase}"
        end

        # Adds an inter-schema reference symbol directly from a page-plan
        # occurrence (a definition the schema's relationships do not
        # reference, but the page's svgmap lists).
        def ensure_xref_node(schema_name:, definition_name:, alias_name: nil,
                             kind: nil, display_schema: nil,
                             display_definition: nil)
          key = self.class.xref_key(schema_name, definition_name)
          existing = @nodes_by_key[key]
          if existing
            if alias_name && !alias_name.casecmp?(definition_name)
              add_rename_label(existing, alias_name)
            end
            existing.metadata[:frame] ||= frame_for(kind) if kind
            existing.frame = existing.metadata[:frame]
            return key
          end

          target_schema = find_schema(schema_name)
          display_schema ||= target_schema ? target_schema.id.to_s : schema_name.to_s
          display_definition ||= find_definition_in(target_schema, definition_name)&.id ||
            definition_name.to_s
          content = [Dim.label("#{display_schema}.#{display_definition}", "title")]
          if alias_name && !alias_name.casecmp?(display_definition)
            content << Dim.label(alias_name, "member")
          end
          frame = frame_for(kind)
          record = NodeRecord.new(
            key: key,
            kind: :xref,
            id: "xref-#{display_schema}.#{display_definition}",
            content: content,
            shape: "rounded",
            frame: frame,
            metadata: {
              frame: frame,
              schema: display_schema,
              definition: display_definition,
              renames: [],
            },
          )
          register_node(record)
          key
        end

        # Resolves a reference (or a type expression) to a node key.
        # Returns [key, kind] or nil when the definition cannot be named.
        def resolve_reference(reference, entity_only: false)
          node = read(reference)
          return nil if node.nil?
          return resolve_type(node, entity_only: entity_only) unless reference_like?(node)

          name = reference_id(node)
          return nil if name.nil? || name.empty?

          local_key = local_definition_key(name, entity_only: entity_only)
          return local_key if local_key

          base = base_path_parts(node)
          if base && base.length >= 2
            external_key = external_key_for(base[-2], base[-1], name)
            return external_key if external_key
          end

          interface_key = resolve_through_interfaces(name)
          return interface_key if interface_key

          nil
        end

        # The USE/REFERENCE interface kind by which +schema+ exposes the
        # named definition of +target_schema_id+, or nil.
        def interface_kind(schema_name, definition_name)
          interface_kind_for(schema_name, definition_name, definition_name)
        end

        def frames_for_interface(schema, target_schema_id, original_name = nil)
          interfaces(schema).each do |interface|
            target = interface_schema_id(interface)
            next unless target&.casecmp?(target_schema_id.to_s)

            items = interface_items(interface)
            if items.empty?
              return frame_for(read(interface.kind)) if original_name.nil? ||
                find_definition_in(find_schema(target), original_name)
            elsif original_name.nil? || items.any? do |item|
              item[:original].casecmp?(original_name) ||
                  item[:alias].casecmp?(original_name)
            end
              return frame_for(read(interface.kind))
            end
          end
          nil
        end

        private

        def build
          build_local_keys
          build_definition_nodes
          map_direct_inverses
          compute_branch_groups
          emit_subtype_edges
          emit_attribute_edges
          emit_type_edges
          emit_subtype_constraint_edges
        end

        def build_local_keys
          @local_keys = {}
          entities(schema).each do |entity|
            @local_keys[entity.id.to_s.downcase] = "entity:#{entity.id.to_s.downcase}"
          end
          types(schema).each do |type|
            @local_keys[type.id.to_s.downcase] = "type:#{type.id.to_s.downcase}"
          end
          subtype_constraints(schema).each do |constraint|
            @local_keys[constraint.id.to_s.downcase] =
              "sc:#{constraint.id.to_s.downcase}"
          end
        end

        def build_definition_nodes
          entities(schema).each { |entity| add_entity_node(entity) }
          types(schema).each { |type| add_type_node(type) }
          subtype_constraints(schema).each do |constraint|
            add_subtype_constraint_node(constraint)
          end
        end

        def add_entity_node(entity)
          key = "entity:#{entity.id.to_s.downcase}"
          name = entity.id.to_s
          name = "*#{name}" if @entity_rule_ids.include?(name.downcase)
          content = []
          content << Dim.label("(AE)", "title") if read(entity.abstract_entity)
          content << Dim.label("(ABS)", "title") if read(entity.abstract) && !read(entity.abstract_entity)
          content << Dim.label(name, "title")
          record = NodeRecord.new(
            key: key,
            kind: :entity,
            id: "entity-#{entity.id}",
            content: content,
            shape: "rect",
            metadata: { entity: entity, definition_id: entity.id.to_s },
          )
          register_definition(key, record)
        end

        def add_type_node(type)
          key = "type:#{type.id.to_s.downcase}"
          underlying = read(type.underlying_type)
          attrs = {
            key: key,
            kind: :type,
            id: "type-#{type.id}",
            shape: "rect",
            metadata: {
              type: type,
              definition_id: type.id.to_s,
              underlying: underlying,
              form: type_form(underlying),
            },
          }
          attrs[:stroke] = "dashed"
          case underlying
          when Expressir::Model::DataTypes::Select
            attrs[:bars] = "left"
            star = read(underlying.generic_entity) || type_where_constrained?(type)
            attrs[:content] = [Dim.label(constructed_title(type, star), "title")]
          when Expressir::Model::DataTypes::Enumeration
            attrs[:bars] = "right"
            star = type_where_constrained?(type)
            attrs[:content] = [Dim.label(constructed_title(type, star), "title")]
          else
            star = type_where_constrained?(type)
            name = type.id.to_s
            name = "*#{name}" if star
            attrs[:content] = [Dim.label(name, "title")]
          end
          register_definition(key, NodeRecord.new(**attrs))
        end

        def type_form(underlying)
          case underlying
          when Expressir::Model::DataTypes::Select then :select
          when Expressir::Model::DataTypes::Enumeration then :enumeration
          else :defined
          end
        end

        def constructed_title(type, star)
          underlying = read(type.underlying_type)
          parts = []
          parts << "(EX)" if underlying.respond_to?(:extensible) && read(underlying.extensible)
          name = type.id.to_s
          name = "*#{name}" if star
          parts << name
          parts.join(" ")
        end

        def type_where_constrained?(type)
          Array(read(type.where_rules)).any?
        end

        def add_subtype_constraint_node(constraint)
          key = "sc:#{constraint.id.to_s.downcase}"
          content = []
          content << Dim.label("(ABS)", "title") if read(constraint.abstract)
          name = constraint.id.to_s
          name = "*#{name}" if read(constraint.supertype_expression)
          content << Dim.label(name, "title")
          record = NodeRecord.new(
            key: key,
            kind: :subtype_constraint,
            id: "sc-#{constraint.id}",
            content: content,
            shape: "ellipse",
            metadata: { constraint: constraint, definition_id: constraint.id.to_s },
          )
          register_definition(key, record)
        end

        def map_direct_inverses
          entities(schema).each do |entity|
            inverse_attributes(entity).each do |inverse|
              explicit = direct_inverse_target(entity, inverse)
              next unless explicit

              owner, attribute = explicit
              @direct_inverses[[owner.id.to_s.downcase, attribute.id.to_s.downcase]] <<
                { inverse: inverse, entity: entity }
              @direct_inverse_ids << inverse.object_id
            end
          end
        end

        def direct_inverse_target(entity, inverse)
          expression = read(inverse.expression)
          explicit_name = reference_id(expression)
          return nil unless explicit_name

          base = unwrap_aggregate(read(inverse.type))
          base_entity_name = reference_id(base)
          return nil unless base_entity_name

          base_entity = find_local_entity(base_entity_name)
          return nil unless base_entity

          candidate_entities = [base_entity] + base_entity.supertype_closure
          candidate_entities.each do |candidate|
            explicit_attributes(candidate).each do |attribute|
              next unless attribute.id.to_s.casecmp?(explicit_name)

              explicit_base = unwrap_aggregate(read(attribute.type))
              explicit_base_name = reference_id(explicit_base)
              next unless explicit_base_name&.casecmp?(entity.id.to_s)

              return [candidate, attribute]
            end
          end
          nil
        rescue StandardError
          nil
        end

        def compute_branch_groups
          entities(schema).each do |entity|
            @branch_groups[entity.id.to_s.downcase] = branch_groups(schema, entity)
          end
        end

        def emit_subtype_edges
          emitted_groups = {}
          entities(schema).each do |entity|
            Array(read(entity.subtype_of)).each_with_index do |reference, index|
              supertype_key = resolve_reference(reference, entity_only: true)
              next unless supertype_key

              supertype_record = @nodes_by_key[supertype_key]
              supertype_id = supertype_record&.metadata&.fetch(:definition_id, nil) ||
                reference_id(reference)
              labels = if supertype_id
                         branch_marker_labels(supertype_id, entity, emitted_groups)
                       else
                         []
                       end
              add_edge(
                id: "subtype-#{entity.id}-#{index}",
                source_key: supertype_key,
                target_key: "entity:#{entity.id.to_s.downcase}",
                style: "generalization",
                line: "thick",
                ends: { "target" => "open-circle" },
                labels: labels,
              )
            end
          end
        end

        # Labels the subtype edge with the marker (`1`/`&`) of every
        # branch group it closes, once per group (on the group's first
        # emitted subtype edge).
        def branch_marker_labels(supertype_id, subtype_entity, emitted)
          groups = @branch_groups[supertype_id.to_s.downcase] || []
          subtype_id = subtype_entity.id.to_s.downcase
          groups.each_with_index.filter_map do |group, index|
            next unless group[:members].include?(subtype_id)

            key = "#{supertype_id.downcase}:#{index}"
            next if emitted[key]

            emitted[key] = true
            {
              "text" => group[:marker],
              "placement" => "source",
              "side" => "above",
            }
          end
        end

        # The supertype marker lookup keys on the resolved supertype's
        # referenced name; a local supertype resolves by definition id.
        def supertype_reference_id(reference)
          reference_id(reference)
        end

        def reference_name(key)
          @nodes_by_key[key]&.metadata&.fetch(:definition_id, nil) || key.split(":").last
        end

        def emit_attribute_edges
          entities(schema).each do |entity|
            attribute_names = constrained_attribute_names(entity)
            entity_attributes(entity).each do |attribute|
              kind = attribute_kind(attribute)
              if kind == Expressir::Model::Declarations::Attribute::INVERSE
                next if direct_inverse?(entity, attribute)

                emit_indirect_inverse(entity, attribute)
                next
              end

              target_key = resolve_reference(read(attribute.type))
              next unless target_key

              suffix = aggregate_suffix(read(attribute.type))
              labels = []
              if kind == Expressir::Model::Declarations::Attribute::DERIVED
                labels << {
                  "text" => role_label(attribute, prefix: "(DER)",
                                                  constrained: attribute_names.include?(attribute.id.to_s.downcase),
                                                  suffix: suffix),
                  "placement" => "source",
                  "side" => "above",
                }
                edge_prefix = "derived"
              else
                labels << {
                  "text" => role_label(attribute,
                                       constrained: attribute_names.include?(attribute.id.to_s.downcase),
                                       suffix: suffix),
                  "placement" => "source",
                  "side" => "above",
                }
                edge_prefix = "attr"
                @direct_inverses[[entity.id.to_s.downcase, attribute.id.to_s.downcase]].each do |direct|
                  inverse = direct[:inverse]
                  inverse_owner = direct[:entity]
                  labels << {
                    "text" => role_label(inverse,
                                         prefix: "(INV)",
                                         constrained: constrained_attribute_names(inverse_owner).include?(inverse.id.to_s.downcase),
                                         suffix: aggregate_suffix(read(inverse.type))),
                    "placement" => "source",
                    "side" => "below",
                  }
                end
              end

              add_edge(
                id: "#{edge_prefix}-#{entity.id}-#{attribute.id}",
                source_key: "entity:#{entity.id.to_s.downcase}",
                target_key: target_key,
                style: "association",
                line: read(attribute.optional) ? "dashed" : "solid",
                ends: { "target" => "open-circle" },
                labels: labels,
              )
            end
          end
        end

        def direct_inverse?(_entity, attribute)
          @direct_inverse_ids.include?(attribute.object_id)
        end

        def constrained_attribute_names(entity)
          attrs = entity_attributes(entity)
          unique_ids = unique_constrained_attribute_ids(entity)
          where_ids = where_constrained_attribute_ids(entity, attrs)
          (unique_ids + where_ids).uniq
        end

        def role_label(attribute, prefix: nil, constrained: false,
                       suffix: nil)
          parts = []
          parts << "(RT)" if redeclaration(attribute)
          parts << prefix if prefix
          name = attribute_name_text(attribute)
          name = "*#{name}" if constrained
          parts << name
          parts << suffix if suffix
          parts.join(" ")
        end

        def emit_indirect_inverse(entity, inverse)
          base = unwrap_aggregate(read(inverse.type))
          target_key = resolve_reference(base)
          return unless target_key

          labels = [
            {
              "text" => role_label(inverse, prefix: "(INV)",
                                            constrained: constrained_attribute_names(entity).include?(inverse.id.to_s.downcase),
                                            suffix: aggregate_suffix(read(inverse.type))),
              "placement" => "target",
              "side" => "above",
            },
          ]
          original = original_explicit_attribute(inverse)
          if original
            labels << {
              "text" => "(#{original[:entity]}.#{original[:attribute]})",
              "placement" => "target",
              "side" => "below",
            }
          end
          add_edge(
            id: "inverse-#{entity.id}-#{inverse.id}",
            source_key: target_key,
            target_key: "entity:#{entity.id.to_s.downcase}",
            style: "reference",
            line: "solid",
            ends: { "target" => "open-circle" },
            labels: labels,
          )
        end

        def original_explicit_attribute(inverse)
          name = reference_id(read(inverse.expression))
          return nil unless name

          entities(schema).each do |candidate|
            explicit_attributes(candidate).each do |attribute|
              next unless attribute.id.to_s.casecmp?(name)

              return { entity: candidate.id, attribute: attribute.id }
            end
          end
          nil
        end

        def emit_type_edges
          types(schema).each do |type|
            underlying = read(type.underlying_type)
            type_key = "type:#{type.id.to_s.downcase}"
            emit_constructed_extension(type, underlying)
            case underlying
            when Expressir::Model::DataTypes::Select
              emit_select_edges(type, underlying)
            when Expressir::Model::DataTypes::Enumeration
              nil
            else
              emit_defined_type_edge(type, underlying, type_key)
            end
          end
        end

        def emit_constructed_extension(type, underlying)
          return unless underlying.respond_to?(:based_on)

          based_on = read(underlying.based_on)
          return unless based_on

          base_key = resolve_reference(based_on)
          return unless base_key

          add_edge(
            id: "extend-#{type.id}",
            source_key: base_key,
            target_key: "type:#{type.id.to_s.downcase}",
            style: "generalization",
            line: "thick",
            ends: { "target" => "open-circle" },
            labels: [],
          )
        end

        def emit_select_edges(type, select)
          Array(read(select.items)).each_with_index do |item, index|
            target_key = resolve_reference(item)
            next unless target_key

            item_name = reference_id(item) || index.to_s
            add_edge(
              id: "select-#{type.id}-#{item_name}",
              source_key: "type:#{type.id.to_s.downcase}",
              target_key: target_key,
              style: "association",
              line: "solid",
              ends: { "target" => "open-circle" },
              labels: [],
            )
          end
        end

        def emit_defined_type_edge(type, underlying, type_key)
          return unless underlying

          suffix = aggregate_suffix(underlying)
          base = unwrap_aggregate(underlying)
          target_key = resolve_reference(base)
          return unless target_key

          labels = []
          if suffix
            labels << {
              "text" => suffix,
              "placement" => "source",
              "side" => "above",
            }
          end
          add_edge(
            id: "type-#{type.id}-repr",
            source_key: type_key,
            target_key: target_key,
            style: "association",
            line: "solid",
            ends: { "target" => "open-circle" },
            labels: labels,
          )
        end

        def emit_subtype_constraint_edges
          subtype_constraints(schema).each do |constraint|
            sc_key = "sc:#{constraint.id.to_s.downcase}"
            supertype_key = resolve_reference(read(constraint.applies_to),
                                              entity_only: true)
            if supertype_key
              add_edge(
                id: "sc-#{constraint.id}-super",
                source_key: sc_key,
                target_key: supertype_key,
                style: "dependency",
                line: "dashed",
                ends: { "target" => "open-arrow" },
                labels: [],
              )
            end
            Array(read(constraint.total_over)).each do |reference|
              target_key = resolve_reference(reference, entity_only: true)
              next unless target_key

              target_name = reference_id(reference)
              add_edge(
                id: "sc-#{constraint.id}-total-#{target_name}",
                source_key: sc_key,
                target_key: target_key,
                style: "dependency",
                line: "solid",
                ends: { "target" => "open-arrow" },
                labels: [],
              )
            end
          end
        end

        def explicit_attributes(entity)
          Array(read(entity.attributes)).select do |attribute|
            attribute.instance_of?(Expressir::Model::Declarations::Attribute)
          end
        end

        def register_definition(key, record)
          @definition_keys << key
          register_node(record)
        end

        def register_node(record)
          @nodes_by_key[record.key] = record
          @nodes << record
          record
        end

        def add_edge(id:, source_key:, target_key:, style:, line:, ends:,
                     labels:)
          return nil unless @nodes_by_key.key?(source_key) &&
            @nodes_by_key.key?(target_key)

          edge = EdgeRecord.new(
            id: id,
            key: id,
            source_key: source_key,
            target_key: target_key,
            style: style,
            line: line,
            ends: ends,
            labels: labels,
            metadata: {},
          )
          if @edges_by_key.key?(id)
            edge.id = "#{id}-#{@edges.length}"
            edge.key = edge.id
          end
          @edges_by_key[edge.key] = edge
          @edges << edge
          edge
        end

        # ---- resolution ----

        def reference_like?(node)
          node.is_a?(Expressir::Model::References::SimpleReference) ||
            node.is_a?(Expressir::Model::References::AttributeReference) ||
            node.is_a?(Expressir::Model::References::GroupReference) ||
            node.is_a?(String)
        end

        def resolve_type(type, entity_only: false)
          node = read(type)
          return nil if node.nil?
          if reference_like?(node)
            return resolve_reference(node, entity_only: entity_only)
          end

          name = simple_type_name(node)
          return ensure_simple_node(name) if name

          if aggregate?(node)
            return resolve_type(read(node.base_type), entity_only: entity_only)
          end

          if node.respond_to?(:id) && read(node.id)
            local = local_definition_key(read(node.id), entity_only: entity_only)
            return local if local
          end

          nil
        end

        def ensure_simple_node(name)
          key = "simple:#{name.downcase}"
          return key if @nodes_by_key.key?(key)

          record = NodeRecord.new(
            key: key,
            kind: :simple,
            id: "simple-#{name}",
            content: [Dim.label(name, "title")],
            shape: "rect",
            bars: "right",
            metadata: { simple_type: name },
          )
          register_node(record)
          key
        end

        def local_definition_key(name, entity_only: false)
          key = @local_keys[name.to_s.downcase]
          return nil unless key
          return nil if entity_only && !key.start_with?("entity:")

          key
        end

        def external_key_for(schema_name, definition_name, referenced_name)
          kind = interface_kind_for(schema_name, definition_name, referenced_name)
          alias_name = if referenced_name && !referenced_name.casecmp?(definition_name)
                         referenced_name
                       end
          ensure_xref_node(schema_name: schema_name,
                           definition_name: definition_name,
                           alias_name: alias_name,
                           kind: kind)
        end

        def resolve_through_interfaces(name)
          whole_schema = nil
          interfaces(schema).each do |interface|
            target = interface_schema_id(interface)
            next unless target

            items = interface_items(interface)
            if items.empty?
              # Whole-schema interface: every definition of the target
              # schema is visible; claim the name when the target schema
              # is loaded and defines it, or when nothing more specific
              # matches and the target schema is not loaded.
              whole_schema ||= [target, read(interface.kind)]
              if find_definition_in(find_schema(target), name)
                return ensure_xref_node(schema_name: target,
                                        definition_name: name,
                                        kind: read(interface.kind))
              end
              next
            end
            item = items.find do |candidate|
              candidate[:alias].casecmp?(name) ||
                candidate[:original].casecmp?(name)
            end
            next unless item

            alias_name = if name.casecmp?(item[:original])
                           nil
                         elsif !item[:alias].casecmp?(item[:original])
                           item[:alias]
                         end
            return ensure_xref_node(schema_name: target,
                                    definition_name: item[:original],
                                    alias_name: alias_name,
                                    kind: read(interface.kind))
          end

          if whole_schema && find_schema(whole_schema[0]).nil?
            return ensure_xref_node(schema_name: whole_schema[0],
                                    definition_name: name,
                                    kind: whole_schema[1])
          end
          nil
        end

        def interface_kind_for(schema_name, definition_name, referenced_name)
          interfaces(schema).each do |interface|
            target = interface_schema_id(interface)
            next unless target&.casecmp?(schema_name.to_s)

            items = interface_items(interface)
            return read(interface.kind) if items.empty?

            return read(interface.kind) if items.any? do |item|
              item[:original].casecmp?(definition_name.to_s) ||
                item[:alias].casecmp?(referenced_name.to_s) ||
                item[:alias].casecmp?(definition_name.to_s)
            end
          end
          nil
        end

        def frame_for(kind)
          case kind
          when Expressir::Model::Declarations::Interface::USE then "solid"
          when Expressir::Model::Declarations::Interface::REFERENCE then "dashed"
          end
        end

        def add_rename_label(record, alias_name)
          renames = record.metadata[:renames] ||= []
          return if renames.any? { |name| name.casecmp?(alias_name) }
          return if record.content.any? { |block| block["text"].casecmp?(alias_name) }

          renames << alias_name
          record.content << Dim.label(alias_name, "member")
        end

        def find_local_entity(name)
          entities(schema).find { |entity| entity.id.to_s.casecmp?(name.to_s) }
        end

        def find_schema(name)
          return nil unless @repository.respond_to?(:schemas)

          Array(@repository.schemas).compact.find do |candidate|
            candidate.id.to_s.casecmp?(name.to_s)
          end
        end

        def find_definition_in(target_schema, name)
          return nil unless target_schema

          candidates = []
          candidates.concat(Array(read(target_schema.entities)))
          candidates.concat(Array(read(target_schema.types)))
          candidates.concat(Array(read(target_schema.subtype_constraints)))
          candidates.find { |candidate| candidate.id.to_s.casecmp?(name.to_s) }
        end

        def schema_container(schema)
          current = schema&.parent
          while current
            return current if current.respond_to?(:schemas) && Array(current.schemas).compact.any?

            current = current.respond_to?(:parent) ? current.parent : nil
          end
          nil
        end
      end
    end
  end
end
