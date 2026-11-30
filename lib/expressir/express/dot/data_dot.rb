# frozen_string_literal: true

module Expressir
  module Express
    # Population GraphViz emitter — port of eeng
    # kernel/dot-graph.lisp `:data` graph: entity nodes (red
    # ellipses), instance nodes (magenta boxes, complex instances as
    # magenta subgraph clusters), entity→instance edges (red) and
    # used-in edges (blue).
    class DataDot
      def initialize(population, name: "population")
        @population = population
        @name = name.tr(" ", "-")
      end

      def write(io = nil)
        owned = io.nil?
        io ||= +""

        entities = {}
        @population.instances.each_value do |record|
          each_keyword(record) do |keyword|
            lower = keyword.downcase
            entities[lower] ||= keyword
          end
        end

        io << "// -*- Mode: Dot -*-\n\n"
        io << "//\n// Stats go here\n//\n\n"
        io << "digraph #{@name} {\n"
        io << "//\n// ENTITY Nodes\n//\n"
        entities.each do |lower, keyword|
          io << "e_#{lower} [label=\"#{keyword}\",shape=ellipse,color=red];\n"
        end
        io << "\n"
        io << "//\n// Instance Nodes\n//\n"
        instance_nodes(io)
        io << "\n"
        io << "//\n// Edges\n//\n\n"
        instance_edges(io)
        io << "}\n"
        owned ? io : nil
      end

      private

      def each_keyword(record, &)
        case record
        when P21::ComplexRecord
          record.records.each { |part| yield(part.keyword) }
        when P21::Record
          yield(record.keyword)
        end
      end

      # Instance keys arrive "#id"; the dot node ids use the bare id.
      def instance_nodes(io)
        @population.instances.each do |key, record|
          id = key.to_s.delete_prefix("#")
          case record
          when P21::ComplexRecord
            io << "subgraph cluster_#{id} {\n"
            io << "  color=magenta;\n"
            io << "  label=\"##{id}\";\n"
            record.records.each_with_index do |part, index|
              io << "  e#{id}p#{index + 1} [label=\"#{part.keyword}\",shape=box];\n"
            end
            io << "}\n"
          when P21::Record
            io << "i#{id} [label=\"##{id}\",shape=box,color=magenta];\n"
          end
        end
      end

      def instance_edges(io)
        used_in = build_used_in
        @population.instances.each do |key, record|
          id = key.to_s.delete_prefix("#")
          case record
          when P21::ComplexRecord
            record.records.each do |part|
              io << "e_#{part.keyword.downcase} -> cluster_#{id} [color=red];"
            end
            Array(used_in[key.to_s.delete_prefix("#").to_i]).each do |user|
              io << "i#{user} -> cluster_#{id} [color=blue];"
            end
          when P21::Record
            io << "e_#{record.keyword.downcase} -> i#{id} [color=red];\n"
            Array(used_in[key.to_s.delete_prefix("#").to_i]).each do |user|
              io << "i#{user} -> i#{id} [arrowhead=dot,color=blue];\n"
            end
            io << "\n"
          end
        end
      end

      # Every instance that references the target id, in instance
      # order (the runtime's pushnew: one entry per referencing
      # instance).
      def build_used_in
        used_in = Hash.new { |h, k| h[k] = [] }
        @population.instances.each do |key, record|
          user = key.to_s.delete_prefix("#").to_i
          collect_refs(record).each do |target|
            used_in[target] << user unless used_in[target].include?(user)
          end
        end
        used_in
      end

      def collect_refs(record)
        refs = []
        walk = lambda do |value|
          case value
          when Array then value.each { |v| walk.call(v) }
          when P21::TypedValue then walk.call(value.value)
          when String
            id = value[/\A#(\d+)\z/, 1]
            refs << id.to_i if id
          end
        end
        record_params(record).each { |param| walk.call(param) }
        refs
      end

      def record_params(record)
        case record
        when P21::ComplexRecord then record.records.flat_map(&:params)
        when P21::Record then record.params
        else []
        end
      end
    end
  end
end
