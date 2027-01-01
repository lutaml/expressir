# frozen_string_literal: true

require "spec_helper"

module ModelVisitorSpecHelpers
  class RecordingVisitor < Expressir::Express::ModelVisitor
    attr_reader :visited

    def initialize
      super
      @visited = []
    end

    def visit(node)
      @visited << node
      super
    end
  end

  class EntityRecorder < Expressir::Express::ModelVisitor
    attr_reader :entity_ids

    def initialize
      super
      @entity_ids = []
    end

    def visit(node)
      @entity_ids << node.id if node.is_a?(Expressir::Model::Declarations::Entity)
      super
    end
  end
end

RSpec.describe Expressir::Express::ModelVisitor do
  let(:source) do
    <<~EXPRESS
      SCHEMA visitor_schema;
        CONSTANT
          c : INTEGER := 1;
        END_CONSTANT;
        TYPE label = STRING;
        END_TYPE;
        ENTITY point;
          x, y : REAL;
        WHERE
          WR1 : SIZEOF(x) > 0;
        END_ENTITY;
        ENTITY line;
          a : point;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end
  let(:model) { Expressir::Express::Parser.from_exp(source) }

  # The declared-attribute traversal contract: every ModelElement-valued
  # attribute, in declared order, scalar attributes included.
  def reference_walk(node, out = [])
    out << node
    node.class.attributes.each_key do |symbol|
      next if Expressir::Model::ModelElement::SKIP_ATTRIBUTES.include?(symbol)

      value = node.public_send(symbol)
      case value
      when Array
        value.each do |val|
          reference_walk(val, out) if val.is_a?(Expressir::Model::ModelElement)
        end
      when Expressir::Model::ModelElement
        reference_walk(value, out)
      end
    end
    out
  end

  it "visits every ModelElement descendant in declared-attribute order" do
    visitor = ModelVisitorSpecHelpers::RecordingVisitor.new
    visitor.visit(model)

    expected = reference_walk(model)
    expect(visitor.visited.map(&:object_id)).to eq(expected.map(&:object_id))
    expect(visitor.visited).to include(
      a_kind_of(Expressir::Model::Declarations::Schema),
      a_kind_of(Expressir::Model::Declarations::Entity),
      a_kind_of(Expressir::Model::Declarations::Type),
      a_kind_of(Expressir::Model::Expressions::BinaryExpression),
    )
  end

  it "invokes a subclass #visit override for every descendant" do
    visitor = ModelVisitorSpecHelpers::EntityRecorder.new
    visitor.visit(model)

    expect(visitor.entity_ids).to eq(%w[point line])
  end
end
