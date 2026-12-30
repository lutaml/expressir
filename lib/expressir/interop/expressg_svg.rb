# frozen_string_literal: true

require "json"
require "moxml"

module Expressir
  module Interop
    # Renders an EXPRESS-G DIM 0.1 document (Expressir::Express::
    # ExpressgExporter, expressir#671) as a standalone SVG diagram
    # (expressir#1007). Entities, SELECT and ENUMERATION types become
    # boxes carrying their member blocks; generalization, association,
    # reference and dependency edges are drawn as relation lines with
    # the EXPRESS-G markers (hollow triangle for SUBTYPE OF, open arrow
    # for associations and references). Positions in the source DIM are
    # honoured when every node carries them; otherwise a deterministic
    # layered layout places supertypes above subtypes and spreads each
    # layer horizontally. The document is built with moxml's node API
    # — no hand-serialized XML strings.
    class ExpressgSvg
      SVG_NAMESPACE = "http://www.w3.org/2000/svg"
      FONT_FAMILY = "Helvetica, Arial, sans-serif"
      MARGIN = 24
      COLUMN_GAP = 48
      LAYER_GAP = 64
      LINE_HEIGHT = 22
      HEADER_BASELINE = 24
      HEADER_ROLES = %w[title stereotype].freeze

      Box = Struct.new(:x, :y, :width, :height, keyword_init: true) do
        def center_x = x + (width / 2.0)
        def center_y = y + (height / 2.0)
      end

      def self.render(document)
        new(document).render
      end

      # Builds a renderer from an EXPRESS schema by exporting it to the
      # DIM model first.
      def self.from_schema(schema)
        document = Expressir::Express::ExpressgExporter.new(schema).export
        new(document)
      end

      def initialize(document)
        @document = normalize_document(document)
        @graph = @document["graph"] || {}
        @nodes = Array(@graph["children"])
        @edges = Array(@graph["edges"])
      end

      # The rendered SVG document as a String.
      def render
        boxes, width, height = layout
        ctx = Moxml::Context.new
        doc = ctx.create_document
        root = svg_root(doc, width, height)
        doc.add_child(root)
        root.add_child(defs_element(doc))
        root.add_child(edges_element(doc, boxes))
        root.add_child(nodes_element(doc, boxes))
        doc.to_xml
      end

      alias export render

      private

      # Accepts a DIM Hash, a DIM JSON String, or an EXPRESS schema
      # (exported to the DIM model first).
      def normalize_document(document)
        return JSON.parse(document) if document.is_a?(String)
        return document if document.is_a?(Hash)

        Expressir::Express::ExpressgExporter.new(document).export
      end

      # ---- layout ----

      def layout
        return positioned_layout if positioned?

        layered_layout
      end

      def positioned?
        @nodes.any? && @nodes.all? { |node| node["x"] && node["y"] }
      end

      def positioned_layout
        boxes = @nodes.to_h do |node|
          width, height = node_size(node)
          [node["id"], Box.new(x: node["x"].to_f, y: node["y"].to_f,
                               width: width, height: height)]
        end
        right = boxes.values.map { |box| box.x + box.width }.max || 0
        bottom = boxes.values.map { |box| box.y + box.height }.max || 0
        [boxes, (right + MARGIN).ceil, (bottom + MARGIN).ceil]
      end

      def layered_layout
        sizes = @nodes.to_h { |node| [node["id"], node_size(node)] }
        layers = layer_groups
        max_width = layers.map { |layer| row_width(layer, sizes) }.max || 0
        boxes = {}
        y = MARGIN
        layers.each do |layer|
          row = row_width(layer, sizes)
          x = MARGIN + ((max_width - row) / 2.0)
          row_height = layer.map { |node| sizes[node["id"]].last }.max || 0
          layer.each do |node|
            width, height = sizes[node["id"]]
            boxes[node["id"]] = Box.new(x: x, y: y, width: width, height: height)
            x += width + COLUMN_GAP
          end
          y += row_height + LAYER_GAP
        end
        height = layers.empty? ? MARGIN * 2 : y - LAYER_GAP + MARGIN
        [boxes, (max_width + (2 * MARGIN)).ceil, height.ceil]
      end

      def row_width(layer, sizes)
        widths = layer.map { |node| sizes[node["id"]].first }
        return 0 if widths.empty?

        widths.sum + (COLUMN_GAP * (widths.length - 1))
      end

      # Supertype-first layers: a node sits one layer below its
      # generalization targets, ordered by the DIM document order.
      def layer_groups
        levels = node_levels
        max_level = levels.values.max || 0
        (0..max_level).filter_map do |level|
          ids = @nodes.map { |node| node["id"] }
            .select { |id| levels[id] == level }
          ids.filter_map { |id| node_by_id[id] }
        end
      end

      def node_levels
        levels = {}
        @nodes.each { |node| compute_level(node["id"], levels, []) }
        levels
      end

      def compute_level(id, levels, visiting)
        return levels[id] if levels.key?(id)
        return 0 if visiting.include?(id)

        visiting += [id]
        supertype_levels = (generalization_targets[id] || []).filter_map do |target|
          compute_level(target, levels, visiting) if node_by_id.key?(target)
        end
        levels[id] = supertype_levels.empty? ? 0 : supertype_levels.max + 1
      end

      def generalization_targets
        @generalization_targets ||= @edges.each_with_object({}) do |edge, map|
          next unless edge["style"] == "generalization"

          source = Array(edge["sources"]).first
          target = Array(edge["targets"]).first
          next unless source && target

          (map[source] ||= []) << target
        end
      end

      def node_by_id
        @node_by_id ||= @nodes.to_h { |node| [node["id"], node] }
      end

      def node_size(node)
        content = Array(node["content"])
        width = [(node["width"] || 0).to_f, content_width(content)].max
        height = [(node["height"] || 0).to_f,
                  24 + (LINE_HEIGHT * content.length)].max
        [width <= 0 ? 220.0 : width, height <= 0 ? 24.0 : height]
      end

      def content_width(content)
        content.map do |block|
          24 + (block["text"].to_s.length * char_width(block["role"]))
        end.max || 0
      end

      def char_width(role)
        case role
        when "title" then 8.0
        when "stereotype" then 6.2
        else 6.8
        end
      end

      # ---- SVG elements ----

      def svg_root(doc, width, height)
        root = doc.create_element("svg")
        root.set_attributes(
          "xmlns" => SVG_NAMESPACE,
          "width" => width.to_s,
          "height" => height.to_s,
          "viewBox" => "0 0 #{width} #{height}",
        )
        root
      end

      def defs_element(doc)
        defs = doc.create_element("defs")
        defs.add_child(marker_element(
                         doc, "generalization",
                         ref_x: "12",
                         path_attributes: {
                           "fill" => "#ffffff", "stroke" => "#374151",
                           "stroke-width" => "1.5", "stroke-linejoin" => "round"
                         },
                         path_data: "M 0 0 L 12 6 L 0 12 z"
                       ))
        {
          "association" => "#4b5563",
          "reference" => "#4b5563",
          "dependency" => "#6b7280",
        }.each do |name, stroke|
          defs.add_child(marker_element(
                           doc, name,
                           ref_x: "11",
                           path_attributes: {
                             "fill" => "none", "stroke" => stroke,
                             "stroke-width" => "1.5",
                             "stroke-linejoin" => "round"
                           },
                           path_data: "M 1 1 L 11 6 L 1 11"
                         ))
        end
        defs.add_child(marker_element(
                         doc, "composition",
                         ref_x: "0",
                         path_attributes: {
                           "fill" => "#374151", "stroke" => "#374151",
                           "stroke-width" => "1.2"
                         },
                         path_data: "M 0 6 L 6 0 L 12 6 L 6 12 z"
                       ))
        defs
      end

      def marker_element(doc, name, ref_x:, path_attributes:, path_data:)
        marker = doc.create_element("marker")
        marker.set_attributes(
          "id" => "marker-#{name}",
          "viewBox" => "0 0 12 12",
          "refX" => ref_x,
          "refY" => "6",
          "markerWidth" => "12",
          "markerHeight" => "12",
          "orient" => "auto",
          "markerUnits" => "userSpaceOnUse",
        )
        path = doc.create_element("path")
        path.set_attributes(path_attributes.merge("d" => path_data))
        marker.add_child(path)
        marker
      end

      def nodes_element(doc, boxes)
        group = doc.create_element("g")
        group.set_attributes("class" => "nodes")
        @nodes.each do |node|
          box = boxes[node["id"]]
          next unless box

          group.add_child(node_element(doc, node, box))
        end
        group
      end

      def node_element(doc, node, box)
        kind = node_kind(node)
        group = doc.create_element("g")
        group.set_attributes(
          "id" => "node-#{node['id']}",
          "class" => "node #{kind}",
          "data-node-id" => node["id"].to_s,
        )
        group.add_child(node_box(doc, box, kind))
        header_blocks = header_block_count(node)
        if header_blocks < Array(node["content"]).length
          group.add_child(header_separator(doc, box, header_blocks))
        end
        Array(node["content"]).each_with_index do |block, index|
          group.add_child(label_element(doc, block, box, index))
        end
        group
      end

      def node_box(doc, box, kind)
        rect = doc.create_element("rect")
        attrs = {
          "class" => "node-box",
          "x" => coord(box.x),
          "y" => coord(box.y),
          "width" => coord(box.width),
          "height" => coord(box.height),
          "rx" => "4",
          "fill" => kind == "entity" ? "#ffffff" : "#f9fafb",
          "stroke" => kind == "entity" ? "#1f2937" : "#4b5563",
          "stroke-width" => "1.5",
        }
        attrs["stroke-dasharray"] = "5 3" unless kind == "entity"
        rect.set_attributes(attrs)
        rect
      end

      def header_separator(doc, box, header_blocks)
        y = box.y + (header_blocks * LINE_HEIGHT) + 8
        path = doc.create_element("path")
        path.set_attributes(
          "class" => "node-header-separator",
          "d" => "M #{coord(box.x)} #{coord(y)} L " \
                 "#{coord(box.x + box.width)} #{coord(y)}",
          "stroke" => "#d1d5db",
          "stroke-width" => "1",
          "fill" => "none",
        )
        path
      end

      def header_block_count(node)
        Array(node["content"])
          .take_while { |block| HEADER_ROLES.include?(block["role"]) }
          .length
      end

      def label_element(doc, block, box, index)
        role = block["role"] || "member"
        text = block["text"].to_s
        style = label_style(role, text)
        element = doc.create_element("text")
        attrs = {
          "class" => "label #{style[:class]}",
          "x" => coord(box.x + 12),
          "y" => coord(box.y + HEADER_BASELINE + (LINE_HEIGHT * index)),
          "font-family" => FONT_FAMILY,
          "font-size" => style[:size],
          "fill" => style[:fill],
        }
        attrs["font-weight"] = "bold" if style[:bold]
        attrs["font-style"] = "italic" if style[:italic]
        attrs["letter-spacing"] = "0.5" if role == "stereotype"
        element.set_attributes(attrs)
        element.add_child(doc.create_text(text))
        element
      end

      def label_style(role, text)
        case role
        when "title"
          { class: "title", size: "14", fill: "#111827", bold: true }
        when "stereotype"
          { class: "stereotype", size: "10", fill: "#6b7280" }
        when "note"
          { class: "note", size: "11", fill: "#4b5563", italic: true }
        else
          member_style(text)
        end
      end

      def member_style(text)
        if text.start_with?("DERIVE ")
          { class: "member derived", size: "12", fill: "#6b7280",
            italic: true }
        elsif text.start_with?("INVERSE ")
          { class: "member inverse", size: "12", fill: "#6b7280",
            italic: true }
        else
          { class: "member", size: "12", fill: "#111827" }
        end
      end

      def node_kind(node)
        stereotype = Array(node["content"])
          .find { |block| block["role"] == "stereotype" }
          &.fetch("text", nil)
        id = node["id"].to_s
        return "entity" if stereotype == "ENTITY" || id.start_with?("entity-")
        return "select" if stereotype == "SELECT" || id.start_with?("type-")
        if stereotype == "ENUMERATION" || id.start_with?("enum-")
          return "enumeration"
        end

        "type"
      end

      def edges_element(doc, boxes)
        group = doc.create_element("g")
        group.set_attributes("class" => "edges")
        @edges.each do |edge|
          element = edge_element(doc, edge, boxes)
          group.add_child(element) if element
        end
        group
      end

      def edge_element(doc, edge, boxes)
        source = boxes[Array(edge["sources"]).first]
        target = boxes[Array(edge["targets"]).first]
        return nil unless source && target

        start_point = border_point(source, target)
        end_point = border_point(target, source)
        return nil if start_point == end_point

        start_point, end_point = offset_points(
          start_point, end_point, edge_offsets[edge["id"]].to_f
        )
        style = edge_style(edge["style"])
        group = doc.create_element("g")
        group.set_attributes(
          "id" => "edge-#{edge['id']}",
          "class" => "edge #{style[:name]}",
          "data-edge-id" => edge["id"].to_s,
          "data-style" => style[:name],
        )
        group.add_child(edge_line(doc, start_point, end_point, style))
        label = edge["label"].is_a?(Hash) ? edge["label"]["text"] : nil
        if label
          group.add_child(edge_label(doc, label, start_point, end_point))
        end
        group
      end

      # Parallel edges between the same pair of boxes are shifted apart
      # along the normal so overlapping relations stay readable.
      def edge_offsets
        @edge_offsets ||= begin
          groups = Hash.new { |hash, key| hash[key] = [] }
          @edges.each do |edge|
            source = Array(edge["sources"]).first
            target = Array(edge["targets"]).first
            next unless source && target

            groups[[source, target].sort] << edge["id"]
          end
          groups.each_with_object({}) do |(_pair, ids), offsets|
            next if ids.length < 2

            ids.each_with_index do |id, index|
              offsets[id] = (index - ((ids.length - 1) / 2.0)) * 10.0
            end
          end
        end
      end

      def offset_points(start_point, end_point, offset)
        return [start_point, end_point] if offset.zero?

        dx = end_point[0] - start_point[0]
        dy = end_point[1] - start_point[1]
        length = Math.sqrt((dx * dx) + (dy * dy))
        return [start_point, end_point] if length.zero?

        nx = -dy / length * offset
        ny = dx / length * offset
        [[start_point[0] + nx, start_point[1] + ny],
         [end_point[0] + nx, end_point[1] + ny]]
      end

      def edge_style(style)
        case style
        when "generalization"
          { name: "generalization", stroke: "#374151", width: "1.5",
            marker: "generalization" }
        when "reference"
          { name: "reference", stroke: "#4b5563", width: "1.2",
            dash: "6 4", marker: "reference" }
        when "dependency"
          { name: "dependency", stroke: "#6b7280", width: "1.2",
            dash: "4 4", marker: "dependency" }
        when "composition"
          { name: "composition", stroke: "#374151", width: "1.3",
            start_marker: "composition" }
        else
          { name: style || "association", stroke: "#4b5563", width: "1.2",
            marker: "association" }
        end
      end

      def edge_line(doc, start_point, end_point, style)
        line = doc.create_element("line")
        attrs = {
          "class" => "edge-line",
          "x1" => coord(start_point[0]),
          "y1" => coord(start_point[1]),
          "x2" => coord(end_point[0]),
          "y2" => coord(end_point[1]),
          "stroke" => style[:stroke],
          "stroke-width" => style[:width],
        }
        attrs["stroke-dasharray"] = style[:dash] if style[:dash]
        if style[:marker]
          attrs["marker-end"] = "url(#marker-#{style[:marker]})"
        end
        if style[:start_marker]
          attrs["marker-start"] = "url(#marker-#{style[:start_marker]})"
        end
        line.set_attributes(attrs)
        line
      end

      def edge_label(doc, text, start_point, end_point)
        element = doc.create_element("text")
        element.set_attributes(
          "class" => "label edge-label",
          "x" => coord((start_point[0] + end_point[0]) / 2.0),
          "y" => coord(((start_point[1] + end_point[1]) / 2.0) - 4),
          "text-anchor" => "middle",
          "font-family" => FONT_FAMILY,
          "font-size" => "11",
          "fill" => "#374151",
        )
        element.add_child(doc.create_text(text.to_s))
        element
      end

      # The point where the ray from one box's centre toward the
      # other's centre crosses the first box's border.
      def border_point(from_box, to_box)
        dx = to_box.center_x - from_box.center_x
        dy = to_box.center_y - from_box.center_y
        return [from_box.center_x, from_box.center_y] if dx.zero? && dy.zero?

        tx = dx.zero? ? Float::INFINITY : (from_box.width / 2.0) / dx.abs
        ty = dy.zero? ? Float::INFINITY : (from_box.height / 2.0) / dy.abs
        scale = [tx, ty].min
        [from_box.center_x + (dx * scale),
         from_box.center_y + (dy * scale)]
      end

      def coord(value)
        format("%.1f", value)
      end
    end
  end
end
