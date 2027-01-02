# frozen_string_literal: true

require "json"

module Expressir
  module Interop
    module Expressg
      # DIM 0.2 construction, honest-size estimation and structural
      # validation (etassia/docs#26, etassia/etassia-rs#113,
      # expressir#1055).
      module Dim
        DIM_VERSION = "0.2"
        NOTATION = "express-g"

        DEFAULT_LAYOUT_OPTIONS = {
          "elk.algorithm" => "layered",
          "elk.direction" => "RIGHT",
          "elk.spacing.nodeNode" => "48",
          "elk.layered.spacing.nodeNodeBetweenLayers" => "120",
        }.freeze
        DEFAULT_EDGE_LAYOUT_OPTIONS = {
          "edge.routing" => "orthogonal",
        }.freeze

        SHAPES = %w[rect rounded ellipse].freeze
        STROKES = %w[solid dashed].freeze
        BARS = %w[none left right].freeze
        FRAMES = %w[none solid dashed].freeze
        STYLES = %w[association generalization composition dependency
                    reference].freeze
        LINES = %w[solid dashed thick].freeze
        END_STYLES = %w[none open-circle open-arrow].freeze
        SIDES = %w[above below left right].freeze
        PLACEMENTS = %w[source middle target].freeze
        CONTENT_ROLES = %w[title member stereotype note].freeze

        MIN_WIDTH = 100
        HORIZONTAL_PADDING = 24
        CHARACTER_WIDTH = 8
        MIN_HEIGHT = 40
        VERTICAL_PADDING = 20
        LINE_HEIGHT = 20

        # A node side shared by several relationship lines needs one row
        # per line: the renderer's edge label box is 20 units high and
        # spreads side anchors across the full side of a tall node.
        PORT_ROW_HEIGHT = 20
        PORT_VERTICAL_PADDING = 16
        # The renderer measures edge label text at 7.2 units per character
        # plus 8 units of padding.
        LABEL_CHARACTER_WIDTH = 7.2
        LABEL_PADDING = 8
        DEFAULT_LAYER_SPACING = 120
        # Orthogonal routes between two layers each get their own track;
        # give the gap room for the labels and for enough vertical tracks,
        # capped so a deep multi-layer graph does not grow without bound.
        ROUTE_TRACK_SPACING = 5
        ROUTE_LAYER_MARGIN = 24
        MAX_EDGE_SPACING = 200

        NODE_KEYS = %w[id x y width height shape stroke bars frame divider
                       content link ports layoutOptions children].freeze
        EDGE_KEYS = %w[id sources targets style line ends labels label link
                       layoutOptions sections].freeze
        DOCUMENT_KEYS = %w[dim notation title description graph].freeze
        GRAPH_KEYS = %w[id layoutOptions children edges].freeze
        LINK_KEYS = %w[href title target].freeze
        LABEL_KEYS = %w[text placement side offset role width height].freeze

        module_function

        def label(text, role = "title")
          { "kind" => "label", "text" => text.to_s, "role" => role }
        end

        # rubocop:disable-next Metrics/ParameterLists
        def node(id:, content:, shape: "rect", stroke: nil, bars: nil,
                 frame: nil, divider: false, link: nil, width: nil,
                 height: nil)
          content = Array(content)
          width ||= node_width(content)
          height ||= node_height(content)
          document = {
            "id" => sanitize_id(id),
            "width" => width,
            "height" => height,
            "shape" => shape || "rect",
          }
          document["stroke"] = stroke if present_value?(stroke, "solid")
          document["bars"] = bars if present_value?(bars, "none")
          document["frame"] = frame if present_value?(frame, "none")
          document["divider"] = true if divider
          document["content"] = content
          document["link"] = link if link
          document
        end

        def edge(id:, sources:, targets:, style: "association",
                 line: "solid", ends: nil, labels: [], link: nil)
          normalized_ends = normalize_ends(ends)
          document = {
            "id" => sanitize_id(id),
            "sources" => Array(sources).map { |source| sanitize_id(source) },
            "targets" => Array(targets).map { |target| sanitize_id(target) },
            "style" => style,
            "line" => line,
          }
          document["ends"] = normalized_ends unless normalized_ends.empty?
          document["labels"] = labels.map { |entry| normalize_label(entry) }
          document["link"] = link if link
          document["layoutOptions"] = DEFAULT_EDGE_LAYOUT_OPTIONS.dup
          document
        end

        def document(graph_id:, children:, edges:, title: nil,
                     description: nil)
          document = {
            "dim" => DIM_VERSION,
            "notation" => NOTATION,
          }
          document["title"] = title if title
          document["description"] = description if description
          document["graph"] = {
            "id" => sanitize_id(graph_id),
            "layoutOptions" => layout_options(edges),
            "children" => children,
            "edges" => edges,
          }
          document
        end

        def json(document)
          JSON.pretty_generate(document)
        end

        def node_width(content)
          longest = Array(content)
            .map { |block| block["text"].to_s.length }
            .max || 0
          [MIN_WIDTH, HORIZONTAL_PADDING + (CHARACTER_WIDTH * longest)].max
        end

        def node_height(content)
          lines = [Array(content).length, 1].max
          [MIN_HEIGHT, VERTICAL_PADDING + (LINE_HEIGHT * lines)].max
        end

        # The height a node needs to give every relationship line on one
        # side its own port row (and every source label its own text row).
        def port_height(units)
          return MIN_HEIGHT if units < 2

          [MIN_HEIGHT, PORT_VERTICAL_PADDING + (PORT_ROW_HEIGHT * units)].max
        end

        # Grow nodes to fit their relationship lines so the renderer can
        # spread the side anchors and keep source labels legible. Thick
        # inheritance edges share one trunk anchor per node side.
        def apply_port_heights!(children, edges)
          return children if children.empty? || edges.empty?

          source_units = Hash.new(0)
          target_units = Hash.new(0)
          thick_sources = {}
          thick_targets = {}
          edges.each do |edge|
            sources = Array(edge["sources"])
            targets = Array(edge["targets"])
            next if sources == targets && sources.length == 1

            thick = edge["line"] == "thick"
            sources.each do |id|
              next if thick && thick_sources[id]

              thick_sources[id] = true if thick
              source_units[id] += 1
            end
            targets.each do |id|
              next if thick && thick_targets[id]

              thick_targets[id] = true if thick
              target_units[id] += 1
            end
          end
          children.each do |child|
            id = child["id"]
            units = [source_units[id], target_units[id]].max
            next if units < 2

            needed = port_height(units)
            current = child["height"].to_f
            child["height"] = needed if needed > current
          end
          children
        end

        # Layer spacing sized for the diagram: enough room for the widest
        # relationship label and one orthogonal route track per edge.
        def layout_options(edges)
          options = DEFAULT_LAYOUT_OPTIONS.dup
          spacing = DEFAULT_LAYER_SPACING
          widths = edges.flat_map do |edge|
            labels = Array(edge["labels"])
            labels = labels + [edge["label"]] if edge["label"]
            labels.map { |entry| edge_label_width(entry["text"].to_s) }
          end
          widest = widths.max || 0.0
          spacing = [spacing, (widest + ROUTE_LAYER_MARGIN).ceil].max unless widths.empty?
          unless edges.empty?
            track_spacing = (edges.length * ROUTE_TRACK_SPACING) + ROUTE_LAYER_MARGIN
            spacing = [spacing, track_spacing.clamp(0, MAX_EDGE_SPACING)].max
          end
          options["elk.layered.spacing.nodeNodeBetweenLayers"] = spacing.ceil.to_s
          options
        end

        def edge_label_width(text)
          (text.length * LABEL_CHARACTER_WIDTH) + LABEL_PADDING
        end

        def normalize_ends(ends)
          return {} unless ends.is_a?(Hash)

          %w[source target].each_with_object({}) do |side, result|
            value = ends[side] || ends[side.to_sym]
            next if value.nil? || value == "none"

            result[side] = value
          end
        end

        def normalize_label(entry)
          entry = entry.transform_keys(&:to_s) if entry.is_a?(Hash)
          %w[text placement side offset role width height].each_with_object({}) do |key, result|
            value = entry[key]
            result[key] = value unless value.nil?
          end
        end

        def present_value?(value, default)
          !value.nil? && value != default
        end

        # XML NCName-safe identifier: letters, digits, underscore, hyphen,
        # period; starts with a letter or underscore.
        def sanitize_id(value)
          text = value.to_s.gsub(/[^A-Za-z0-9_.-]/, "_")
          text = "n-#{text}" unless text.match?(/\A[A-Za-z_]/)
          text
        end

        # Structural validation against the DIM 0.2 vocabulary agreed in
        # etassia/docs#26. Returns an array of human-readable errors; an
        # empty array means the document is structurally valid.
        def errors(document)
          list = []
          validate_document(document, list)
          list
        end

        def valid?(document)
          errors(document).empty?
        end

        def validate_document(document, errors)
          unless document.is_a?(Hash)
            errors << "document must be a Hash"
            return
          end

          check_keys(document, DOCUMENT_KEYS, "document", errors)
          errors << 'document "dim" must be "0.2"' unless document["dim"] == DIM_VERSION
          unless document["notation"].is_a?(String) && !document["notation"].empty?
            errors << 'document "notation" must be a non-empty String'
          end
          %w[title description].each do |key|
            next if document[key].nil? || document[key].is_a?(String)

            errors << "document #{key.inspect} must be a String"
          end

          graph = document["graph"]
          unless graph.is_a?(Hash)
            errors << 'document "graph" must be a Hash'
            return
          end

          validate_graph(graph, errors)
        end

        def validate_graph(graph, errors)
          check_keys(graph, GRAPH_KEYS, "graph", errors)
          errors << 'graph "id" must be a String' unless graph["id"].is_a?(String)
          layout = graph["layoutOptions"]
          unless layout.nil? || layout.is_a?(Hash)
            errors << 'graph "layoutOptions" must be a Hash'
          end
          children = graph["children"]
          edges = graph["edges"]
          unless children.is_a?(Array)
            errors << 'graph "children" must be an Array'
            children = []
          end
          unless edges.is_a?(Array)
            errors << 'graph "edges" must be an Array'
            edges = []
          end

          node_ids = []
          children.each_with_index do |node, index|
            validate_node(node, index, node_ids, errors)
          end
          errors << "duplicate node id #{node_ids.tally.select { |_k, v| v > 1 }.keys.inspect}" if node_ids.uniq.length != node_ids.length

          edge_ids = []
          edges.each_with_index do |edge, index|
            validate_edge(edge, index, edge_ids, node_ids, errors)
          end
          errors << "duplicate edge id #{edge_ids.tally.select { |_k, v| v > 1 }.keys.inspect}" if edge_ids.uniq.length != edge_ids.length
        end

        def validate_node(node, index, node_ids, errors)
          unless node.is_a?(Hash)
            errors << "node[#{index}] must be a Hash"
            return
          end
          label = "node[#{index}]"
          check_keys(node, NODE_KEYS, label, errors)
          id = node["id"]
          if id.is_a?(String) && !id.empty?
            node_ids << id
          else
            errors << "#{label} id must be a non-empty String"
          end
          %w[width height].each do |key|
            value = node[key]
            unless value.is_a?(Numeric) && value.positive?
              errors << "#{label} #{key} must be a positive number"
            end
          end
          validate_enum(node, "shape", SHAPES, label, errors)
          validate_enum(node, "stroke", STROKES, label, errors) if node.key?("stroke")
          validate_enum(node, "bars", BARS, label, errors) if node.key?("bars")
          validate_enum(node, "frame", FRAMES, label, errors) if node.key?("frame")
          if node.key?("divider") && ![true, false].include?(node["divider"])
            errors << "#{label} divider must be a boolean"
          end
          validate_content(node["content"], label, errors)
          validate_link(node["link"], label, errors) if node.key?("link")
        end

        def validate_content(content, label, errors)
          unless content.is_a?(Array) && !content.empty?
            errors << "#{label} content must be a non-empty Array"
            return
          end
          content.each_with_index do |block, block_index|
            entry = "#{label}.content[#{block_index}]"
            unless block.is_a?(Hash)
              errors << "#{entry} must be a Hash"
              next
            end
            check_keys(block, %w[kind text role], entry, errors)
            errors << "#{entry} kind must be \"label\"" unless block["kind"] == "label"
            errors << "#{entry} text must be a String" unless block["text"].is_a?(String)
            errors << "#{entry} role must be a String" unless block["role"].is_a?(String)
            unless CONTENT_ROLES.include?(block["role"])
              errors << "#{entry} role must be one of #{CONTENT_ROLES.join(', ')}"
            end
          end
        end

        def validate_edge(edge, index, edge_ids, node_ids, errors)
          unless edge.is_a?(Hash)
            errors << "edge[#{index}] must be a Hash"
            return
          end
          label = "edge[#{index}]"
          check_keys(edge, EDGE_KEYS, label, errors)
          id = edge["id"]
          if id.is_a?(String) && !id.empty?
            edge_ids << id
          else
            errors << "#{label} id must be a non-empty String"
          end
          validate_endpoints(edge, "sources", label, node_ids, errors)
          validate_endpoints(edge, "targets", label, node_ids, errors)
          validate_enum(edge, "style", STYLES, label, errors) if edge.key?("style")
          validate_enum(edge, "line", LINES, label, errors) if edge.key?("line")
          validate_ends(edge["ends"], label, errors) if edge.key?("ends")
          validate_labels(edge["labels"], label, errors) if edge.key?("labels")
          validate_link(edge["link"], label, errors) if edge.key?("link")
        end

        def validate_endpoints(edge, key, label, node_ids, errors)
          values = edge[key]
          unless values.is_a?(Array) && !values.empty?
            errors << "#{label} #{key} must be a non-empty Array"
            return
          end
          values.each do |endpoint|
            errors << "#{label} #{key} entry #{endpoint.inspect} is not a node id" unless endpoint.is_a?(String) && node_ids.include?(endpoint)
          end
        end

        def validate_ends(ends, label, errors)
          unless ends.is_a?(Hash)
            errors << "#{label} ends must be a Hash"
            return
          end
          check_keys(ends, %w[source target], "#{label}.ends", errors)
          %w[source target].each do |side|
            next unless ends.key?(side)

            validate_enum(ends, side, END_STYLES, "#{label}.ends", errors)
          end
        end

        def validate_labels(labels, label, errors)
          unless labels.is_a?(Array)
            errors << "#{label} labels must be an Array"
            return
          end
          labels.each_with_index do |entry, index|
            name = "#{label}.labels[#{index}]"
            unless entry.is_a?(Hash)
              errors << "#{name} must be a Hash"
              next
            end
            check_keys(entry, LABEL_KEYS, name, errors)
            errors << "#{name} text must be a String" unless entry["text"].is_a?(String)
            validate_placement(entry["placement"], name, errors) if entry.key?("placement")
            validate_enum(entry, "side", SIDES, name, errors) if entry.key?("side")
            if entry.key?("offset") && !entry["offset"].is_a?(Numeric)
              errors << "#{name} offset must be a number"
            end
            if entry.key?("role") && !entry["role"].is_a?(String)
              errors << "#{name} role must be a String"
            end
          end
        end

        def validate_placement(value, label, errors)
          allowed = PLACEMENTS.include?(value) ||
            (value.is_a?(Numeric) && value >= 0 && value <= 1)
          errors << "#{label} placement must be source/middle/target or 0..1" unless allowed
        end

        def validate_link(link, label, errors)
          unless link.is_a?(Hash)
            errors << "#{label} link must be a Hash"
            return
          end
          check_keys(link, LINK_KEYS, "#{label}.link", errors)
          unless link["href"].is_a?(String) && !link["href"].empty?
            errors << "#{label}.link href must be a non-empty String"
          end
          %w[title target].each do |key|
            next if link[key].nil? || link[key].is_a?(String)

            errors << "#{label}.link #{key} must be a String"
          end
        end

        def validate_enum(hash, key, allowed, label, errors)
          return if allowed.include?(hash[key])

          errors << "#{label} #{key} must be one of #{allowed.join(', ')}"
        end

        def check_keys(hash, allowed, label, errors)
          extra = hash.keys.map(&:to_s) - allowed
          return if extra.empty?

          errors << "#{label} has unknown field(s): #{extra.sort.join(', ')}"
        end
      end
    end
  end
end
