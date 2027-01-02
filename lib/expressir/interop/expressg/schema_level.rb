# frozen_string_literal: true

module Expressir
  module Interop
    module Expressg
      # Emits the ISO 10303-11:2004 Annex D schema-level diagram: schema
      # symbols (solid box with header divider), USE interfaces (solid
      # line, open circle at the used schema) and REFERENCE interfaces
      # (dashed line, open circle at the referenced schema), with the
      # used/referenced definition names and `original > rename` attached
      # to the relationship line.
      class SchemaLevel
        include ModelSupport

        Entry = Struct.new(:id, :schema, :key, keyword_init: true) do
          def display_id
            schema ? schema.id.to_s : id.to_s
          end
        end

        attr_reader :entries, :repository

        # +schemas+: Schema models or schema name Strings.
        # +instances+: optional Hash schema id (case-insensitive) =>
        #   Array of hotspot href tokens, one per symbol occurrence on the
        #   page (nil token for an unlinked occurrence). Defaults to one
        #   unlinked instance per schema.
        def initialize(schemas, repository: nil, title: nil,
                       description: nil, instances: nil, graph_id: nil)
          @repository = repository
          @schemas_argument = Array(schemas)
          @entries = @schemas_argument.map { |entry| build_entry(entry) }
          @instances = instances
          ids = @entries.map(&:display_id)
          @title = title == false ? nil : (title || "Complete schema level diagram of #{ids.join(', ')} (Page 1 of 1)")
          @description = description == false ? nil : (description || "EXPRESS-G schema level diagram of #{ids.join(', ')}")
          @graph_id = graph_id || "schemas-#{ids.join('-')}"
        end

        def export
          children = []
          entries.each do |entry|
            instance_tokens(entry).each_with_index do |href, index|
              children << schema_node(entry, instance_id(entry, index), href)
            end
          end
          edges = build_edges(Hash.new(0))
          Dim.apply_port_heights!(children, edges)
          Dim.document(
            graph_id: @graph_id,
            title: @title,
            description: @description,
            children: children,
            edges: edges,
          )
        end

        def export_json
          Dim.json(export)
        end

        # Schema id keys in the order entries appear.
        def schema_keys
          entries.map(&:key)
        end

        private

        def build_entry(entry)
          if entry.is_a?(String) || entry.is_a?(Symbol)
            schema = find_schema(entry)
            id = schema ? schema.id.to_s : entry.to_s
            Entry.new(id: id, schema: schema, key: id.downcase)
          else
            Entry.new(id: entry.id.to_s, schema: entry,
                      key: entry.id.to_s.downcase)
          end
        end

        def find_schema(name)
          return nil unless @repository.respond_to?(:schemas)

          Array(@repository.schemas).compact.find do |candidate|
            candidate.id.to_s.casecmp?(name.to_s)
          end
        end

        def instance_tokens(entry)
          tokens = @instances && @instances[entry.key]
          return [nil] if tokens.nil? || tokens.empty?

          tokens
        end

        def instance_id(entry, index)
          base = "schema-#{entry.display_id}"
          index.zero? ? base : "#{base}-occ#{index + 1}"
        end

        def schema_node(entry, node_id, href)
          link = href.nil? ? nil : { "href" => href.to_s }
          Dim.node(
            id: node_id,
            content: [Dim.label(entry.display_id, "title")],
            shape: "rect",
            divider: true,
            link: link,
          )
        end

        def build_edges(cursors)
          edges = []
          seen_ids = Hash.new(0)
          entries.each do |source_entry|
            next unless source_entry.schema

            interfaces(source_entry.schema).each do |interface|
              target_name = interface_schema_id(interface)
              next unless target_name

              target_entry = entries.find do |entry|
                entry.key == target_name.downcase
              end
              next unless target_entry

              kind = read(interface.kind).to_s
              edge_id = "#{kind.downcase}-#{source_entry.display_id}-#{target_entry.display_id}"
              seen_ids[edge_id] += 1
              edge_id = "#{edge_id}-#{seen_ids[edge_id]}" if seen_ids[edge_id] > 1
              source_id = pick_instance(source_entry, cursors)
              target_id = pick_instance(target_entry, cursors)
              edges << Dim.edge(
                id: edge_id,
                sources: [source_id],
                targets: [target_id],
                style: kind == Expressir::Model::Declarations::Interface::REFERENCE ? "reference" : "association",
                line: kind == Expressir::Model::Declarations::Interface::REFERENCE ? "dashed" : "solid",
                ends: { "target" => "open-circle" },
                labels: interface_labels(interface),
              )
            end
          end
          edges
        end

        def pick_instance(entry, cursors)
          count = instance_tokens(entry).length
          index = cursors[entry.key] % count
          cursors[entry.key] += 1
          instance_id(entry, index)
        end

        def interface_labels(interface)
          items = interface_items(interface)
          return [] if items.empty?

          texts = items.map do |item|
            if item[:alias].casecmp?(item[:original])
              item[:original]
            else
              "#{item[:original]} > #{item[:alias]}"
            end
          end
          kind = read(interface.kind)
          side = kind == Expressir::Model::Declarations::Interface::REFERENCE ? "below" : "above"
          # Every interface name anchors at the source schema end of the
          # relationship line; the renderer stacks the names outward in
          # array order so a multi-name interface reads as one list.
          texts.map do |text|
            {
              "text" => text,
              "placement" => "source",
              "side" => side,
            }
          end
        end
      end
    end
  end
end
