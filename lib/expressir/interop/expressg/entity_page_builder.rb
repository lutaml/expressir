# frozen_string_literal: true

module Expressir
  module Interop
    module Expressg
      # Builds one entity-level page DIM 0.2 document: the definitions
      # assigned to the page, their support symbols, hotspot occurrence
      # instances, and cross-page origin/target page connectors.
      class EntityPageBuilder
        include ModelSupport

        EdgeDescriptor = Struct.new(:id, :source_key, :target_key, :style,
                                    :line, :ends, :labels, keyword_init: true)

        def initialize(schema:, repository:, graph:, plan:, spec:, assignment:,
                       cross:)
          @schema = schema
          @repository = repository
          @graph = graph
          @plan = plan
          @spec = spec
          @assignment = assignment
          @cross = cross
          @instances = Hash.new { |hash, key| hash[key] = [] }
          @key_order = []
          @records = {}
          @origin_connectors = {}
          @target_connectors = []
        end

        def export
          @page_def_set = @spec.definition_keys.to_h { |key| [key, true] }
          @definition_key_set = @graph.definition_keys.to_h do |key|
            [key, true]
          end
          collect_occurrences
          collect_page_definitions
          collect_connectors
          descriptors = build_edge_descriptors
          children = build_children
          edges = descriptors.filter_map { |descriptor| dim_edge(descriptor) }
          Dim.apply_port_heights!(children, edges)
          Dim.document(
            graph_id: "schema-#{@schema.id}-page-#{@spec.page_number}",
            title: @spec.title,
            description: @spec.description,
            children: children,
            edges: edges,
          )
        end

        private

        def collect_occurrences
          @spec.occurrences.each do |occurrence|
            case occurrence.kind
            when :definition
              collect_definition_occurrence(occurrence)
            when :schema
              key = "schema:#{occurrence.schema.downcase}"
              @records[key] ||= schema_record(occurrence.schema)
              add_instance(key, occurrence.href)
            when :diagram
              key = "anchor:#{occurrence.anchor.downcase}"
              @records[key] ||= anchor_record(occurrence)
              add_instance(key, occurrence.href)
            else
              key = "other:#{occurrence.target}"
              @records[key] ||= placeholder_record(key, occurrence.target)
              add_instance(key, occurrence.href)
            end
          end
        end

        def collect_definition_occurrence(occurrence)
          key = if occurrence.schema&.casecmp?(@schema.id.to_s)
                  local_occurrence_key(occurrence)
                else
                  external_key_for(occurrence)
                end
          add_instance(key, occurrence.href)
        end

        def local_occurrence_key(occurrence)
          key = @graph.definition_key(occurrence.definition)
          return key if key

          key = "placeholder:#{occurrence.target}"
          @records[key] ||= placeholder_record(key, occurrence.target)
          key
        end

        def collect_page_definitions
          @spec.definition_keys.each do |key|
            current = @instances.fetch(key, nil)
            add_instance(key, nil) if current.nil? || current.empty?
          end
        end

        def collect_connectors
          origins = @cross[:origins_by_page][@spec.page_number] || {}
          origins.each do |target_key, info|
            key = origin_connector_key(@spec.page_number, info)
            @origin_connectors[target_key] = key
            @records[key] ||= connector_record(
              key,
              "#{info[:page_number]},#{info[:ref]} #{display_name(target_key)}",
            )
            add_instance(key, nil)
          end
          @cross[:refs].each do |target_key, info|
            next unless info[:page_number] == @spec.page_number

            key = target_connector_key(@spec.page_number, info)
            origins_list = info[:origins].sort.join(",")
            @records[key] ||= connector_record(
              key,
              "#{info[:page_number]},#{info[:ref]} (#{origins_list})",
            )
            add_instance(key, nil)
            @target_connectors << [target_key, key]
          end
        end

        def build_edge_descriptors
          descriptors = []
          @graph.edges.each do |edge|
            descriptor = page_edge_descriptor(edge)
            descriptors << descriptor if descriptor
          end
          @target_connectors.each do |target_key, connector_key|
            existing = @instances.fetch(target_key, nil)
            next unless existing && !existing.empty?

            descriptors << EdgeDescriptor.new(
              id: "pageref-#{@spec.page_number}-#{connector_key.split(':').last}-attach",
              source_key: connector_key,
              target_key: target_key,
              style: "association",
              line: "solid",
              ends: { "target" => "open-circle" },
              labels: [],
            )
          end
          descriptors
        end

        def page_edge_descriptor(edge)
          source_key = edge.source_key
          target_key = edge.target_key
          source_on_page = @page_def_set[source_key]
          target_on_page = @page_def_set[target_key]
          target_assigned = @assignment[target_key]
          return nil unless source_on_page || target_on_page

          if source_on_page
            return descriptor_for(edge, target_key) if target_on_page ||
              support_key?(target_key)

            if target_assigned && target_assigned != @spec.page_number
              origin_key = @origin_connectors[target_key]
              return origin_key ? descriptor_for(edge, origin_key) : nil
            end
            nil
          elsif support_key?(source_key)
            descriptor_for(edge, target_key)
          end
        end

        def descriptor_for(edge, target_key)
          ensure_endpoint_instance(edge.source_key)
          ensure_endpoint_instance(target_key)
          EdgeDescriptor.new(
            id: edge.id,
            source_key: edge.source_key,
            target_key: target_key,
            style: edge.style,
            line: edge.line,
            ends: edge.ends,
            labels: edge.labels,
          )
        end

        def ensure_endpoint_instance(key)
          current = @instances.fetch(key, nil)
          return if current && !current.empty?
          return unless @records.key?(key) || @graph.nodes_by_key.key?(key)

          add_instance(key, nil)
        end

        def add_instance(key, href)
          @key_order << key unless @instances.key?(key)
          @instances[key] << { href: href }
        end

        def build_children
          children = []
          @key_order.each do |key|
            record = @records[key] || @graph.nodes_by_key[key]
            next unless record

            @instances[key].each_with_index do |instance, index|
              base_id = Dim.sanitize_id(record.id)
              node_id = index.zero? ? base_id : "#{base_id}-occ#{index + 1}"
              instance[:node_id] = node_id
              link = instance[:href] ? { "href" => instance[:href].to_s } : nil
              children << Dim.node(
                id: node_id,
                content: record.content,
                shape: record.shape,
                stroke: record.stroke,
                bars: record.bars,
                frame: record.frame,
                divider: record.divider,
                link: link,
              )
            end
          end
          children
        end

        def dim_edge(descriptor)
          source_id = endpoint_node_id(descriptor.source_key, "source")
          target_id = endpoint_node_id(descriptor.target_key, "target")
          return nil unless source_id && target_id

          Dim.edge(
            id: descriptor.id,
            sources: [source_id],
            targets: [target_id],
            style: descriptor.style,
            line: descriptor.line,
            ends: descriptor.ends,
            labels: descriptor.labels,
          )
        end

        def endpoint_node_id(key, side)
          instances = @instances.fetch(key, nil)
          return nil if instances.nil? || instances.empty?

          index = if instances.length == 1
                    0
                  else
                    cursor = "#{key}:#{side}"
                    @cursors ||= Hash.new(0)
                    value = @cursors[cursor] % instances.length
                    @cursors[cursor] += 1
                    value
                  end
          instances[index][:node_id]
        end

        def support_key?(key)
          key.start_with?("simple:", "xref:")
        end

        # ---- records ----

        def placeholder_record(key, target)
          EntityGraph::NodeRecord.new(
            key: key,
            kind: :placeholder,
            id: "placeholder-#{key.split(':', 2).last}",
            content: [Dim.label(target.to_s, "title")],
            shape: "rounded",
            metadata: { target: target.to_s },
          )
        end

        def schema_record(schema_name)
          target = find_schema(schema_name)
          display = target ? target.id.to_s : schema_name.to_s
          EntityGraph::NodeRecord.new(
            key: "schema:#{schema_name.downcase}",
            kind: :schema,
            id: "schema-#{display}",
            content: [Dim.label(display, "title")],
            shape: "rect",
            divider: true,
            metadata: { schema: display },
          )
        end

        def anchor_record(occurrence)
          target_page = occurrence.anchor[/_expg(\d+)\z/, 1]&.to_i
          text = anchor_connector_text(occurrence, target_page)
          EntityGraph::NodeRecord.new(
            key: "anchor:#{occurrence.anchor.downcase}",
            kind: :connector,
            id: "pageref-#{occurrence.anchor}",
            content: [Dim.label(text, "title")],
            shape: "rounded",
            metadata: { anchor: occurrence.anchor, target_page: target_page },
          )
        end

        # An anchor occurrence pointing forward to a later diagram is the
        # origin page connector (`page,ref`, where ref is the target
        # page's reciprocal connector ordinal); an occurrence pointing
        # back to an earlier diagram is the target page connector
        # (`page,ref (origin)`).
        def anchor_connector_text(occurrence, target_page)
          return occurrence.target if target_page.nil?

          if target_page > @spec.page_number
            ref = reciprocal_ordinal(occurrence) || occurrence.ordinal_token
            "#{target_page}, #{ref}"
          else
            "#{@spec.page_number}, #{occurrence.ordinal_token} (#{target_page})"
          end
        end

        def reciprocal_ordinal(occurrence)
          target_diagram = if @plan.respond_to?(:diagrams)
                             @plan.diagrams.find do |diagram|
                               diagram.anchor.casecmp?(occurrence.anchor)
                             end
                           end
          reciprocal = target_diagram&.occurrences&.find do |entry|
            entry.kind == :diagram && entry.anchor&.casecmp?(@spec.anchor)
          end
          reciprocal&.ordinal_token
        end

        def connector_record(key, text)
          EntityGraph::NodeRecord.new(
            key: key,
            kind: :connector,
            id: key.tr(":", "-"),
            content: [Dim.label(text, "title")],
            shape: "rounded",
            metadata: { connector: key },
          )
        end

        # ---- external references ----

        def external_key_for(occurrence)
          schema_name = occurrence.schema
          definition_name = occurrence.definition
          alias_name = nil
          lookup_definition = definition_name
          interfaces(@schema).each do |interface|
            next unless interface_schema_id(interface)&.casecmp?(schema_name)

            items = interface_items(interface)
            item = items.find do |entry|
              entry[:original].casecmp?(definition_name)
            end
            item ||= items.find do |entry|
              entry[:alias].casecmp?(definition_name)
            end
            next unless item

            lookup_definition = item[:original]
            if !item[:alias].casecmp?(item[:original]) &&
                !item[:alias].casecmp?(lookup_definition)
              alias_name = item[:alias]
            end
            break
          end

          key = EntityGraph.xref_key(schema_name, lookup_definition)
          return key if @graph.nodes_by_key.key?(key)

          target_schema = find_schema(schema_name)
          display_schema = target_schema ? target_schema.id.to_s : schema_name.to_s
          target_definition = find_definition(target_schema, lookup_definition)
          display_definition = target_definition ? target_definition.id.to_s : lookup_definition.to_s
          kind = @graph.interface_kind(schema_name, lookup_definition)
          @graph.ensure_xref_node(
            schema_name: schema_name,
            definition_name: lookup_definition,
            alias_name: alias_name,
            kind: kind,
            display_schema: display_schema,
            display_definition: display_definition,
          )
        end

        def find_schema(name)
          return nil unless @repository.respond_to?(:schemas)

          Array(@repository.schemas).compact.find do |candidate|
            candidate.id.to_s.casecmp?(name.to_s)
          end
        end

        def find_definition(target_schema, name)
          return nil unless target_schema

          candidates = []
          candidates.concat(Array(read(target_schema.entities)))
          candidates.concat(Array(read(target_schema.types)))
          candidates.concat(Array(read(target_schema.subtype_constraints)))
          candidates.find { |candidate| candidate.id.to_s.casecmp?(name.to_s) }
        end

        def display_name(key)
          record = @graph.nodes_by_key[key]
          record&.metadata&.fetch(:definition_id, nil) || key.split(":").last
        end

        def origin_connector_key(origin_page, info)
          "origin:#{origin_page}:#{info[:page_number]}:#{info[:ref]}"
        end

        def target_connector_key(page_number, info)
          "target:#{page_number}:#{info[:ref]}"
        end
      end
    end
  end
end
