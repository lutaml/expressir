# frozen_string_literal: true

module Expressir
  module Express
    # Entity-path GraphViz emitter — port of eeng
    # kernel/dot-graph.lisp `:path` graph: consecutive entity names
    # connected by attribute references (direct or through
    # aggregates), supertype/subtype relations, and SELECT-type
    # chains. Boxes are entities; ovals are SELECT types.
    class PathDot
      def initialize(schema, entity_names, repository,
                     sub_color: nil, super_color: nil,
                     attribute_color: nil, select_color: nil)
        @schema = schema
        @names = entity_names
        @repository = repository
        @sub_color = sub_color
        @super_color = super_color
        @attribute_color = attribute_color
        @select_color = select_color

        locals = (Array(schema.entities) + Array(schema.types))
        globals = repository.schemas.flat_map { |s| Array(s.entities) + Array(s.types) }
        @by_name = (globals + locals).to_h { |d| [d.id.downcase, d] }
        @owner_of = repository.schemas.flat_map do |s|
          (Array(s.entities) + Array(s.types)).map { |d| [d, s.id.downcase] }
        end.to_h
      end

      # Returns [nodes, paths]: nodes is a list of resolved
      # declarations (eengine's push order — the requested names
      # reversed, discovered select types prepended), paths a list of
      # [link, from, to] where link is an attribute name (String),
      # :super, :sub, or :select.
      def collect
        nodes = []
        seen = {}.compare_by_identity
        @names.each do |name|
          decl = @by_name[name.downcase]
          next unless decl && !seen.key?(decl)

          # eengine pushes each resolved declaration onto the front.
          nodes.unshift(decl)
          seen[decl] = true
        end
        edges = paths
        # Attribute paths through SELECT chains pushnew the discovered
        # select types into the node set (eengine's node walk).
        edges.each do |link, from, to|
          next unless link.is_a?(String)

          nodes.unshift(from) unless seen.key?(from)
          seen[from] = true
          Array(to).each do |node|
            next unless node.is_a?(Model::ModelElement)

            unless seen.key?(node)
              nodes.unshift(node)
              seen[node] = true
            end
          end
        end
        [nodes, edges]
      end

      def write(io = nil)
        owned = io.nil?
        io ||= +""

        nodes, edges = collect
        first = nodes.first

        io << "// -*- Mode: Dot -*-\n\n\n"
        io << "// eengine --dot -graph path ...\n\n"
        io << "// Entity:\n"
        @names.each { |name| io << "//   \"#{name}\"\n" }
        io << "//   \n\n"
        io << "// Nodes:\n"
        nodes.each { |node| io << "//   #{node.id.downcase}\n" }
        io << "//   \n\n"
        io << "// Paths:\n"
        edges.each do |link, from, to|
          io << "//   #{link_label(link)} #{from.id.downcase} #{to.id.downcase}\n"
        end
        io << "//   \n\n"

        clusters = Hash.new { |h, k| h[k] = [] }
        # eengine pushnews nodes into their schema bucket — prepend.
        nodes.each { |node| clusters[@owner_of[node] || ""].unshift(node) }

        io << "digraph #{first.id.downcase}_path {\n"
        clusters.each do |schema_name, cluster_nodes|
          io << "  subgraph cluster_#{schema_name} {\n"
          io << "      style=rounded;\n"
          io << "      label=#{schema_name};\n"
          cluster_nodes.each do |node|
            case node
            when Model::Declarations::Entity
              io << "    #{node.id.downcase} [shape=box,style=rounded];\n"
            when Model::Declarations::Type
              color = @select_color ? ",color=#{@select_color}" : ""
              io << "    #{node.id.downcase} [shape=oval#{color}];\n"
            end
          end
          io << "  }\n"
        end

        edges.each do |link, from, to|
          f = from.id.downcase
          t = to.id.downcase
          case link
          when :sub
            color = @sub_color ? ",color=#{@sub_color}" : ""
            io << "\n  #{f} -> #{t} [label=\"sub\"#{color}];\n"
          when :super
            color = @super_color ? ",color=#{@super_color}" : ""
            io << "\n  #{f} -> #{t} [label=\"super\"#{color}];\n"
          when :select
            io << "  #{f} -> #{t}\n"
          else
            color = @attribute_color ? ",color=#{@attribute_color}" : ""
            io << "\n  #{f} -> #{t} [label=\"#{link}\"#{color}];\n"
          end
        end
        io << "}\n"
        owned ? io : nil
      end

      private

      # eengine's connect-nodes: the first relation found wins —
      # direct attribute, reverse direct, aggregate element (either
      # direction), supertype, subtype, then SELECT chains.
      def connect(node1, node2)
        attrs1 = entity_attrs(node1)
        attrs2 = entity_attrs(node2)

        attrs1.each do |attr|
          base = plain_base_type(attr)
          next unless base&.downcase == node2.id.downcase

          return [[attr.id.downcase, node1, node2]]
        end
        attrs2.each do |attr|
          base = plain_base_type(attr)
          next unless base&.downcase == node1.id.downcase

          return [[attr.id.downcase, node2, node1]]
        end
        attrs1.each do |attr|
          base = aggregate_base_type(attr)
          next unless base&.downcase == node2.id.downcase

          return [["#{attr.id.downcase}[i]", node1, node2]]
        end
        attrs2.each do |attr|
          base = aggregate_base_type(attr)
          next unless base&.downcase == node1.id.downcase

          return [["#{attr.id.downcase}[i]", node2, node1]]
        end

        if supers_of(node1).any? { |n| n.downcase == node2.id.downcase }
          return [[:super, node1, node2]]
        end
        if supers_of(node2).any? { |n| n.downcase == node1.id.downcase }
          return [[:sub, node1, node2]]
        end

        select_paths(node1, node2) + select_paths(node2, node1)
      end

      def supers_of(entity)
        Array(entity.subtype_of).map do |ref|
          ref.is_a?(Model::References::SimpleReference) ? ref.id : ref.to_s
        end
      end

      # The Paths comment prints links the Lisp way (:super, :sub,
      # :select); attribute links print bare.
      def link_label(link)
        link.is_a?(Symbol) ? ":#{link}" : link
      end

      def entity_attrs(entity)
        Array(entity.attributes) + Array(entity.derived_attributes) +
          Array(entity.inverse_attributes)
      end

      def plain_base_type(attr)
        type = attr.type
        type.is_a?(Model::References::SimpleReference) ? type.id : nil
      end

      def aggregate_base_type(attr)
        type = attr.type
        return unless type.respond_to?(:base_type)

        base = type.base_type
        base.is_a?(Model::References::SimpleReference) ? base.id : nil
      end

      # eengine's chase-selects: the shortest chain of SELECT types
      # from an attribute's select type down to the target.
      def chase_selects(target, types, seen = {}.compare_by_identity)
        paths = []
        types.each do |type|
          next if seen.key?(type)
          next unless type.is_a?(Model::Declarations::Type)

          select = type.underlying_type
          next unless select.is_a?(Model::DataTypes::Select)

          members = Array(select.items).filter_map do |item|
            item.is_a?(Model::References::SimpleReference) ? @by_name[item.id.downcase] : item
          end
          if members.any? { |m| m.id.downcase == target.id.downcase }
            return [[:select, type, target]]
          end

          next_level = members.select do |m|
            m.is_a?(Model::Declarations::Type) &&
              m.underlying_type.is_a?(Model::DataTypes::Select)
          end
          chase_selects(target, next_level, seen.merge(type => true)).each do |path|
            paths << [:select, type, *path.drop(1)]
          end
        end
        paths
      end

      def select_paths(node1, node2)
        paths = []
        entity_attrs(node1).each do |attr|
          attr_name = attr.id.downcase
          base = select_type_of(attr)
          next unless base

          chase_selects(node2, [base]).each do |path|
            paths << [attr_name, node1, path]
          end
        end
        paths
      end

      # The attribute's referenced Type declaration when it selects.
      def select_type_of(attr)
        type = attr.type
        base = nil
        if type.is_a?(Model::References::SimpleReference)
          base = type.id
        elsif type.respond_to?(:base_type) &&
            type.base_type.is_a?(Model::References::SimpleReference)
          base = type.base_type.id
        end
        return nil unless base

        decl = @by_name[base.downcase]
        return nil unless decl.is_a?(Model::Declarations::Type)

        decl if decl.underlying_type.is_a?(Model::DataTypes::Select)
      end

      def paths
        resolved = @names.filter_map { |name| @by_name[name.downcase] }
        out = []
        resolved.each_cons(2) do |a, b|
          found = connect(a, b)
          out.concat(found)
        end
        expand_selects(out)
      end

      # Attribute paths whose third element is a (:select ...) chain
      # split into the attribute edge plus :select edges per hop.
      def expand_selects(paths)
        out = []
        paths.each do |link, from, to|
          if to.is_a?(Array) && to.first == :select
            chain = to.drop(1)
            out << [link, from, chain.first]
            chain.each_cons(2) { |a, b| out << [:select, a, b] }
          else
            out << [link, from, to]
          end
        end
        out
      end
    end
  end
end
