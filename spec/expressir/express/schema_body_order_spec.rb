# frozen_string_literal: true

require "spec_helper"

# ISO 10303-11 §5.1: schema-body items come in any order. The grammar
# pinned constantDecl to one slot, so a CONSTANT block after a TYPE or
# FUNCTION failed to parse (issue #847); constants now ride the body
# item list wherever they sit, with declaration_order keeping its
# pre-#847 shape (constants excluded) so constants-first files — the
# entire real corpus — stay byte-identical.
RSpec.describe "schema-body declaration order" do
  %i[core ruby].each do |lane|
    describe "#{lane} lane" do
      # The core lane exercises this from ext v0.1.74 (rs#211); the
      # ruby lane through the compiled artifact.
      def parse(source, lane)
        if lane == :core
          Expressir::Express::Parser.from_exp(source, skip_references: true)
        else
          Expressir::Express::Parser.from_exp(source, skip_references: true, use_native: false)
        end
      end

      {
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
      }.each do |label, spec_case|
        it "collects constants #{label}" do
          schema = parse(spec_case[:source], lane).schemas.first
          aggregate_failures do
            expect(schema.constants.map(&:id)).to eq(spec_case[:constants])
            expect(schema.types.map(&:id)).to eq(spec_case[:types]) if spec_case[:types]
            expect(schema.entities.map(&:id)).to eq(spec_case[:entities]) if spec_case[:entities]
            expect(schema.functions.map(&:id)).to eq(spec_case[:functions]) if spec_case[:functions]
            expect(schema.declaration_order).to eq(spec_case[:order])
          end
        end
      end
    end
  end
end
