# frozen_string_literal: true

require "spec_helper"

# ISO 10303-11 §5.1: schema-body items come in any order. The grammar
# pinned constantDecl to one slot, so a CONSTANT block after a TYPE or
# FUNCTION failed to parse (issue #847); constants now ride the body
# item list wherever they sit, with declaration_order keeping its
# pre-#847 shape (constants excluded) so constants-first files — the
# entire real corpus — stay byte-identical.
#
# The ruby lane carries the fixed grammar through the compiled
# artifact; the core lane only from the ext whose rs asset matches
# rs#211 — probed at runtime so this spec merges safely before the
# ext bump and exercises both lanes once it lands.
CORE_FIX_READY = begin
  Expressir::Express::Parser.from_exp(
    "SCHEMA order_test;\nTYPE k = STRING;\nEND_TYPE;\n" \
    "CONSTANT c : INTEGER := 3; END_CONSTANT;\nEND_SCHEMA;",
    skip_references: true,
  )
  true
rescue Expressir::Express::Error::SchemaParseFailure, Expressir::Express::Error
  false
end

ORDER_CASES = {
  "type-then-constant" => {
    source: <<~EXP,
      SCHEMA order_test;
      TYPE k = STRING;
      END_TYPE;
      CONSTANT
        c : SET OF STRING := ['a'];
      END_CONSTANT;
      END_SCHEMA;
    EXP
    constants: %w[c],
    types: %w[k],
    order: %w[k],
  },
  "function-then-constant" => {
    source: <<~EXP,
      SCHEMA order_test;
      FUNCTION f(i: INTEGER): INTEGER;
        f := i;
      END_FUNCTION;
      CONSTANT
        c : INTEGER := 3;
      END_CONSTANT;
      END_SCHEMA;
    EXP
    constants: %w[c],
    functions: %w[f],
    order: %w[f],
  },
  "constants-first (the corpus shape)" => {
    source: <<~EXP,
      SCHEMA order_test;
      CONSTANT
        c : INTEGER := 3;
      END_CONSTANT;
      TYPE k = STRING;
      END_TYPE;
      END_SCHEMA;
    EXP
    constants: %w[c],
    types: %w[k],
    order: %w[k],
  },
  "two interleaved CONSTANT blocks" => {
    source: <<~EXP,
      SCHEMA order_test;
      TYPE k = STRING;
      END_TYPE;
      CONSTANT c : INTEGER := 3; END_CONSTANT;
      ENTITY e;
        a : k;
      END_ENTITY;
      CONSTANT d : INTEGER := 4; END_CONSTANT;
      END_SCHEMA;
    EXP
    constants: %w[c d],
    types: %w[k],
    entities: %w[e],
    order: %w[k e],
  },
}.freeze

ORDER_LANES = CORE_FIX_READY ? %i[core ruby] : %i[ruby]

RSpec.describe Expressir::Model::Declarations::Schema, :ruby_lane do
  ORDER_LANES.each do |lane|
    describe "#{lane} lane" do
      def parse(source, lane)
        if lane == :core
          Expressir::Express::Parser.from_exp(source, skip_references: true)
        else
          Expressir::Express::Parser.from_exp(source, skip_references: true, use_native: false)
        end
      end

      ORDER_CASES.each do |label, order_case|
        it "collects constants #{label}" do
          schema = parse(order_case[:source], lane).schemas.first
          aggregate_failures do
            expect(schema.constants.map(&:id)).to eq(order_case[:constants])
            expect(schema.types.map(&:id)).to eq(order_case[:types]) if order_case[:types]
            expect(schema.entities.map(&:id)).to eq(order_case[:entities]) if order_case[:entities]
            expect(schema.functions.map(&:id)).to eq(order_case[:functions]) if order_case[:functions]
            expect(schema.declaration_order).to eq(order_case[:order])
          end
        end
      end
    end
  end
end
