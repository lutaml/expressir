# frozen_string_literal: true

module Expressir
  module Interop
    module Expressg
      # Emits the ISO 10303-11:2004 Annex D entity-level diagram of one
      # schema as a DIM 0.2 document: entities, constructed and defined
      # data types, simple data type symbols, subtype constraints,
      # inter-schema reference symbols, and their EXPRESS-G relationship
      # lines with role names, cardinalities, (DER)/(INV)/(RT) markers,
      # line styles and endpoint glyphs.
      class EntityLevel
        attr_reader :schema, :repository

        def initialize(schema, repository: nil, title: nil, description: nil)
          @schema = schema
          @repository = repository
          @title = title == false ? nil : (title || default_title)
          @description = description == false ? nil : (description || default_description)
        end

        def graph
          @graph ||= EntityGraph.new(schema, repository: repository)
        end

        # The DIM 0.2 document as a Hash.
        def export
          nodes = graph.nodes
          id_by_key = nodes.to_h { |node| [node.key, Dim.sanitize_id(node.id)] }
          edges = graph.edges.filter_map do |edge|
            source = id_by_key[edge.source_key]
            target = id_by_key[edge.target_key]
            next unless source && target

            Dim.edge(
              id: edge.key,
              sources: [source],
              targets: [target],
              style: edge.style,
              line: edge.line,
              ends: edge.ends,
              labels: edge.labels,
            )
          end
          children = nodes.map { |node| dim_node(node) }
          Dim.apply_port_heights!(children, edges)
          Dim.document(
            graph_id: "schema-#{schema.id}",
            title: @title,
            description: @description,
            children: children,
            edges: edges,
          )
        end

        def export_json
          Dim.json(export)
        end

        private

        def dim_node(node)
          Dim.node(
            id: node.id,
            content: node.content,
            shape: node.shape,
            stroke: node.stroke,
            bars: node.bars,
            frame: node.frame,
            divider: node.divider,
          )
        end

        def default_title
          "Complete entity level diagram of #{schema.id} (Page 1 of 1)"
        end

        def default_description
          "EXPRESS-G entity level diagram of schema #{schema.id}"
        end
      end
    end
  end
end
