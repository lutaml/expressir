# frozen_string_literal: true

module Expressir
  module Express
    # Schema-inventory GraphViz emitter — port of eeng
    # kernel/dot-graph.lisp `:schema` graph. One node per declaration
    # (types blue, entities red, subtype constraints/functions black,
    # rules cyan, procedures magenta), dotted red supertype edges and
    # solid blue SELECT-reference edges.
    class SchemaDot
      def initialize(schema)
        @schema = schema
        @by_name = (schema.entities + schema.types + schema.constants)
          .to_h { |d| [d.id.downcase, d] }
      end

      def write(io = nil)
        owned = io.nil?
        io ||= +""
        name = @schema.id.downcase

        io << "// -*- Mode: Dot -*-\n\n"
        io << "// Schema:             #{name}\n"
        io << "// Interfaces:         #{Array(@schema.interfaces).length}\n"
        io << "// Constants:          #{Array(@schema.constants).length}\n"
        io << "// Entities:           #{Array(@schema.entities).length}\n"
        io << "// Functions:          #{Array(@schema.functions).length}\n"
        io << "// Procedures:         #{Array(@schema.procedures).length}\n"
        io << "// Rules:              #{Array(@schema.rules).length}\n"
        io << "// Subtype_Constraint: #{Array(@schema.subtype_constraints).length}\n"
        io << "// Type:               #{Array(@schema.types).length}\n"
        io << "\n"
        io << "digraph #{name} {\n"
        io << "  rankdir=LR;\n\n"

        declaration_groups.each do |decls, color|
          next if decls.empty?

          io << "//\n// #{group_heading(decls.first)}\n//\n"
          io << "node [shape=rectangle,color=#{color}];\n"
          decls.each do |decl|
            io << "#{DotNames.name_for(decl)} [label=\"#{DotNames.label_for(decl)}\"]\n"
          end
          io << "\n"
        end

        io << "//\n// SUPERTYPE Edges\n//\n"
        io << "edge [color=red,label=\"subtype\",style=dotted];\n"
        Array(@schema.entities).each do |entity|
          Array(entity.subtype_of).each do |ref|
            sup = ref.is_a?(Model::References::SimpleReference) ? ref.id : ref.to_s
            io << "e_#{sup.downcase} -> e_#{entity.id.downcase};\n"
          end
        end
        io << "\n"

        io << "//\n// SELECT TYPE Reference Edges\n//\n"
        io << "edge [color=blue,label=\"\",style=solid];\n"
        Array(@schema.types).each do |type|
          next unless type.underlying_type.is_a?(Model::DataTypes::Select)

          Array(type.underlying_type.items).each do |item|
            target = item.is_a?(Model::References::SimpleReference) ? item.id : item.to_s
            node = @by_name[target.downcase]
            target_name = node ? DotNames.name_for(node) : target.downcase
            io << "#{DotNames.type_name(type)} -> #{target_name};\n"
          end
        end
        io << "\n"

        io << "}\n"
        owned ? io : nil
      end

      private

      # eengine's declaration grouping order: types, entities,
      # subtype constraints, functions, rules, procedures.
      def declaration_groups
        [
          [Array(@schema.types), "blue"],
          [Array(@schema.entities), "red"],
          [Array(@schema.subtype_constraints), "black"],
          [Array(@schema.functions), "black"],
          [Array(@schema.rules), "cyan"],
          [Array(@schema.procedures), "magenta"],
        ]
      end

      def group_heading(decl)
        case decl
        when Model::Declarations::Type then "TYPE"
        when Model::Declarations::Entity then "ENTITY"
        when Model::Declarations::SubtypeConstraint then "SUBTYPE_CONSTRAINT"
        when Model::Declarations::Function then "FUNCTION"
        when Model::Declarations::Rule then "RULE"
        when Model::Declarations::Procedure then "PROCEDURE"
        end
      end
    end
  end
end
