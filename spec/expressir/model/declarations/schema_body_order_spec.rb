# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# ISO 10303-11 §5.1: schema-body items come in any order. The grammar
# pinned constantDecl to one slot, so a CONSTANT block after a TYPE or
# FUNCTION failed to parse (issue #847); constants now ride the body
# item list wherever they sit, with declaration_order keeping its
# pre-#847 shape (constants excluded) so constants-first files — the
# entire real corpus — stay byte-identical.
#
# Three grammar instances carry the rule, and each gets a lane here:
# the Ruby DSL (from_exp's default native lane), the compiled edition-2
# artifact (use_native: false), and the expressir-rs engine embedded in
# the extension (from_file's core lane).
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

RSpec.describe Expressir::Model::Declarations::Schema, :ruby_lane do
  def parse_lane(lane, source)
    case lane
    when :dsl
      Expressir::Express::Parser.from_exp(source, skip_references: true)
    when :artifact
      Expressir::Express::Parser.from_exp(source, skip_references: true, use_native: false)
    when :core
      return nil unless Expressir::Express::Core::NATIVE_AVAILABLE

      file = File.join(Dir.mktmpdir, "order_test.exp")
      File.write(file, source)
      Expressir::Express::Parser.from_file(file, skip_references: true)
    end
  end

  %i[dsl artifact core].each do |lane|
    describe "#{lane} lane" do
      ORDER_CASES.each do |label, order_case|
        it "collects constants #{label}" do
          repository = parse_lane(lane, order_case[:source])
          skip "the core lane needs the native extension" unless repository

          schema = repository.schemas.first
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
