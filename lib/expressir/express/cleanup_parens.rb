# frozen_string_literal: true

module Expressir
  module Express
    # The eengine `--cleanup_parens` rewrite (eengine parity):
    # kernel/cleanup-parens.lisp. Scope — the where rules of each
    # entity (the eengine walk touches nothing else). The parse
    # collapses nested paren layers onto one `parenthesized` counter,
    # and the rules below reproduce the eengine paren-node walk
    # exactly:
    #
    # - A parenthesized expression keeps exactly ONE paren layer when
    #   its operator is relational (`=`, `<>`, `<`, `<=`, `>`, `>=`,
    #   `IN`, `==`, `:<>:`) or a boolean connective (`AND`, `ANDOR`,
    #   `OR`, `XOR`); every other parenthesized expression unwraps
    #   fully.
    # - The operands of `AND` / `ANDOR` / `OR` / `XOR` keep their
    #   parens: a parenthesized grouping operand collapses to one
    #   layer (the eengine list rule preserves the operand's outer
    #   paren and only cleans inside it).
    # - The outermost parens of a where-rule expression and of a
    #   `QUERY` body strip unconditionally (the eengine rule-domain
    #   and query rules).
    class CleanupParens
      KEEP_OPS = [
        Model::Expressions::BinaryExpression::EQUAL,
        Model::Expressions::BinaryExpression::NOT_EQUAL,
        Model::Expressions::BinaryExpression::LESS_THAN,
        Model::Expressions::BinaryExpression::LESS_THAN_OR_EQUAL,
        Model::Expressions::BinaryExpression::GREATER_THAN,
        Model::Expressions::BinaryExpression::GREATER_THAN_OR_EQUAL,
        Model::Expressions::BinaryExpression::IN,
        Model::Expressions::BinaryExpression::INSTANCE_EQUAL,
        Model::Expressions::BinaryExpression::INSTANCE_NOT_EQUAL,
        Model::Expressions::BinaryExpression::AND,
        Model::Expressions::BinaryExpression::OR,
        Model::Expressions::BinaryExpression::XOR,
        Model::SupertypeExpressions::BinarySupertypeExpression::ANDOR,
      ].freeze

      GROUPING_OPS = [
        Model::Expressions::BinaryExpression::AND,
        Model::Expressions::BinaryExpression::OR,
        Model::Expressions::BinaryExpression::XOR,
        Model::SupertypeExpressions::BinarySupertypeExpression::ANDOR,
      ].freeze

      # Applies the rewrite to every entity where rule of the schema.
      def self.call(schema)
        new.call(schema)
      end

      def call(schema)
        Array(schema.entities).each do |entity|
          Array(entity.where_rules).each do |where|
            where.expression = cleanup(where.expression)
            minimize(where.expression)
            strip_one(where.expression)
          end
        end
        schema
      end

      def cleanup(node)
        return node unless node.is_a?(Model::ModelElement)

        case node
        when Model::Expressions::BinaryExpression,
             Model::SupertypeExpressions::BinarySupertypeExpression
          node.operand1 = cleanup(node.operand1)
          node.operand2 = cleanup(node.operand2)
          if GROUPING_OPS.include?(node.operator)
            collapse_grouping_operand(node.operand1)
            collapse_grouping_operand(node.operand2)
          else
            minimize(node.operand1)
            minimize(node.operand2)
          end
        when Model::Expressions::QueryExpression
          node.aggregate_source = cleanup(node.aggregate_source)
          minimize(node.aggregate_source)
          node.expression = cleanup(node.expression)
          minimize(node.expression)
          strip_one(node.expression)
        else
          expression_children(node).each do |child|
            cleaned = cleanup(child)
            minimize(cleaned)
          end
        end
        node
      end

      private

      # The paren budget: keep exactly one layer for keep-ops, none
      # otherwise.
      def minimize(node)
        return unless node.is_a?(Model::ModelElement)

        node.parenthesized = if node.parenthesized.to_i.positive? && keep?(node)
                               1
                             else
                               0
                             end
      end

      # A grouping operand's outer paren stays; deeper layers collapse
      # per the normal budget (eengine cleans inside the operand's
      # paren node).
      def collapse_grouping_operand(node)
        return unless node.is_a?(Model::ModelElement)
        return unless node.parenthesized.to_i.positive?

        node.parenthesized = 1
      end

      def strip_one(node)
        return unless node.is_a?(Model::ModelElement)
        return unless node.parenthesized.to_i.positive?

        node.parenthesized -= 1
      end

      def keep?(node)
        (node.is_a?(Model::Expressions::BinaryExpression) ||
          node.is_a?(Model::SupertypeExpressions::BinarySupertypeExpression)) &&
          KEEP_OPS.include?(node.operator)
      end

      # Every ModelElement-valued attribute of the node — the generic
      # expression descent.
      def expression_children(node)
        node.class.attributes.filter_map do |(attr_name, _attr)|
          value = node.public_send(attr_name)
          case value
          when Model::ModelElement then value
          when Array then value.grep(Model::ModelElement)
          end
        end.flatten
      end
    end
  end
end
