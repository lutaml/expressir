# frozen_string_literal: true

module Expressir
  module Express
    # eengine dot-graph.lisp naming conventions: node ids carry a
    # declaration-kind prefix (c_/e_/f_/p_/r_/sc_/t_/te_/ts_/s_),
    # lowercased; type labels carry the declaration kind.
    module DotNames
      module_function

      # The prefixed node id for a declaration.
      def name_for(obj)
        case obj
        when Model::Declarations::Constant then "c_#{obj.id.downcase}"
        when Model::Declarations::Entity then "e_#{obj.id.downcase}"
        when Model::Declarations::Function then "f_#{obj.id.downcase}"
        when Model::Declarations::Procedure then "p_#{obj.id.downcase}"
        when Model::Declarations::Rule then "r_#{obj.id.downcase}"
        when Model::Declarations::Schema then "s_#{obj.id.downcase}"
        when Model::Declarations::SubtypeConstraint then "sc_#{obj.id.downcase}"
        when Model::Declarations::Type then type_name(obj)
        end
      end

      def type_name(type)
        prefix = type_prefix(type)
        "#{prefix}#{type.id.downcase}"
      end

      def type_prefix(type)
        case type.underlying_type
        when Model::DataTypes::Enumeration then "te_"
        when Model::DataTypes::Select then "ts_"
        else "t_"
        end
      end

      # The node label for a declaration.
      def label_for(obj)
        case obj
        when Model::Declarations::Entity then obj.id
        when Model::Declarations::Type then type_label(obj)
        else "#{obj.class.name.split('::').last}\\n#{name_for(obj)}"
        end
      end

      def type_label(type)
        case type.underlying_type
        when Model::DataTypes::Enumeration then "TYPE ENUMERATION\\n#{type.id.downcase}"
        when Model::DataTypes::Select then "TYPE SELECT\\n#{type.id.downcase}"
        else "TYPE\\n#{type.id.downcase}"
        end
      end
    end
  end
end
