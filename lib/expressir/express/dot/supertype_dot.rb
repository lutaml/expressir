# frozen_string_literal: true

module Expressir
  module Express
    # Supertype-tree GraphViz emitter — port of eeng
    # kernel/dot-graph.lisp `:supertype` graph: the supertree of one
    # entity, boxed nodes clustered per schema, edges from supertype
    # to subtype with `arrowhead=odot,penwidth=2.0`.
    class SupertypeDot
      def initialize(entity, repository)
        @entity = entity
        @entities = repository.schemas.flat_map { |s| Array(s.entities) }
          .to_h { |e| [e.id.downcase, e] }
        @owner_of = repository.schemas.flat_map do |schema|
          Array(schema.entities).map { |e| [e, schema.id.downcase] }
        end.to_h
      end

      def write(io = nil)
        owned = io.nil?
        io ||= +""

        edges = supertree(@entity, {})
        ids = {}
        count = 0
        edges.each do |super_ent, sub_ent|
          [super_ent, sub_ent].each do |node|
            key = node.id.downcase
            unless ids.key?(key)
              count += 1
              ids[key] = "node#{count}"
            end
          end
        end

        by_schema = Hash.new { |h, k| h[k] = [] }
        ids.each_key do |key|
          entity = @entities[key]
          by_schema[@owner_of[entity] || ""] << entity
        end

        io << "digraph #{@entity.id.downcase} {\n"
        io << "  node [shape=box];\n"
        io << "  edge [arrowhead=odot,penwidth=2.0];\n"
        io << "\n"
        by_schema.each do |schema_name, entities|
          io << "  subgraph cluster_#{schema_name} {\n"
          io << "    label=\"#{schema_name}\";\n"
          entities.each do |entity|
            io << "    #{ids[entity.id.downcase]} [label=\"#{entity.id.downcase}\"];\n"
          end
          io << "  }\n"
        end
        edges.each do |super_ent, sub_ent|
          io << "  #{ids[super_ent.id.downcase]} -> #{ids[sub_ent.id.downcase]};\n"
        end
        io << "}\n"
        owned ? io : nil
      end

      private

      # The edges from the entity up through every supertype, deepest
      # chain first (eengine's supertree loop: recurse, then collect).
      def supertree(entity, seen)
        return [] if entity.nil? || seen.key?(entity.id.downcase)

        seen[entity.id.downcase] = true
        Array(entity.subtype_of).flat_map do |ref|
          sup_name = ref.is_a?(Model::References::SimpleReference) ? ref.id : ref.to_s
          sup = @entities[sup_name.downcase]
          next [] unless sup

          supertree(sup, seen) + [[sup, entity]]
        end
      end
    end
  end
end
