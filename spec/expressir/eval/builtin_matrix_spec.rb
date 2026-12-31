# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "expressir/eval"

# TODO.compat/07 + issue #1005: the evaluator conformance matrix —
# every ISO 10303-11:2004 clause 14 constant, clause 15 function and
# clause 16 procedure cited per clause with its coverage status, and
# every implemented function and procedure mutation-tested against its
# clause example (the expected result and a deliberately wrong value
# must be distinguished, or the suite fails).
RSpec.describe Expressir::Eval::BuiltinMatrix do
  let(:schema) do
    Expressir::Express::Parser.from_exp(<<~EXPRESS).schemas.first
      SCHEMA m;
        FUNCTION insert_probe(xs : LIST OF INTEGER) : LIST OF INTEGER;
          LOCAL
            work : LIST OF INTEGER := xs;
          END_LOCAL;
          INSERT(work, 9, 1);
          RETURN (work);
        END_FUNCTION;

        FUNCTION remove_probe(xs : LIST OF INTEGER) : LIST OF INTEGER;
          LOCAL
            work : LIST OF INTEGER := xs;
          END_LOCAL;
          REMOVE(work, 2);
          RETURN (work);
        END_FUNCTION;
      END_SCHEMA;
    EXPRESS
  end
  let(:interpreter) { Expressir::Eval::Interpreter.new(schema: schema) }

  it "cites every standard built-in with a clause and a known status" do
    {
      described_class::CONSTANTS => /\A14\.\d+\z/,
      described_class::FUNCTIONS => /\A15\.\d+\z/,
      described_class::PROCEDURES => /\A16\.\d+\z/,
    }.each do |rows, clause_pattern|
      rows.each do |row|
        expect(row.clause).to match(clause_pattern), "#{row.name} clause"
        expect(row.status).to eq(described_class::IMPLEMENTED)
      end
    end
    described_class::EXTENSIONS.each do |row|
      expect(row.status).to eq(described_class::EXTENSION)
    end
  end

  it "covers the ISO 10303-11:2004 clause 14/15/16 inventory in clause order" do
    expect(described_class::CONSTANTS.map(&:name))
      .to eq(%w[CONST_E ? FALSE PI SELF TRUE UNKNOWN])
    expect(described_class::FUNCTIONS.map(&:name)).to eq(%w[
                                                           ABS ACOS ASIN ATAN BLENGTH COS EXISTS EXP FORMAT HIBOUND HIINDEX
                                                           LENGTH LOBOUND LOG LOG2 LOG10 LOINDEX NVL ODD ROLESOF SIN SIZEOF
                                                           SQRT TAN TYPEOF USEDIN VALUE VALUE_IN VALUE_UNIQUE
                                                         ])
    expect(described_class::FUNCTIONS.map(&:clause))
      .to eq((1..29).map { |number| "15.#{number}" })
    expect(described_class::PROCEDURES.map(&:name)).to eq(%w[INSERT REMOVE])
    expect(described_class::PROCEDURES.map(&:clause)).to eq(%w[16.1 16.2])
    expect(described_class::EXTENSIONS.map(&:name)).to eq(%w[ATAN2 BOUNDS])
  end

  it "mutation-tests every implemented function against its clause example" do
    described_class::FUNCTIONS.each do |row|
      arguments, expected, mutation = MATRIX_EXAMPLES.fetch(row.name)
      result = interpreter.call(row.name, arguments)

      expect(result).to eq(expected),
                        "#{row.name} (#{row.clause}) drifted from its clause example"
      expect(result).not_to eq(mutation),
                            "#{row.name}: the mutation survives — the example no longer " \
                            "distinguishes a broken implementation"
    end
  end

  it "mutation-tests every implemented procedure against its clause example" do
    described_class::PROCEDURES.each do |row|
      example = PROCEDURE_EXAMPLES.fetch(row.name)
      input = Expressir::Eval::Values::Aggregate.of(:list, example.fetch(:input))
      result = interpreter.call(example.fetch(:probe), [input])
      expected = Expressir::Eval::Values::Aggregate.of(:list,
                                                       example.fetch(:expected))
      mutation = Expressir::Eval::Values::Aggregate.of(:list,
                                                       example.fetch(:mutation))

      expect(result).to eq(expected),
                        "#{row.name} (#{row.clause}) drifted from its clause example"
      expect(result).not_to eq(mutation),
                            "#{row.name}: the mutation survives — the example no longer " \
                            "distinguishes a broken implementation"
    end
  end

  it "dispatches the non-standard extensions" do
    aggregate = Expressir::Eval::Values::Aggregate.of(:list, [1, 2, 3])
    expect(interpreter.call("ATAN2", [1.0, 1.0]))
      .to be_within(1e-12).of(Math::PI / 4)
    expect(interpreter.call("BOUNDS", [aggregate]))
      .to eq(Expressir::Eval::Values::Aggregate.of(:list, [1, 3]))
  end

  it "rejects unknown builtins" do
    expect { interpreter.call("NOPE", []) }
      .to raise_error(Expressir::Eval::Error, /not implemented/)
  end

  it "generates the matrix deterministically" do
    generations = Array.new(2) { described_class.to_adoc }
    expect(generations.uniq.size).to eq(1)
    expect(described_class.to_adoc).to include("ISO 10303-11 clause 14")
    described_class::ROWS.each do |row|
      expect(described_class.to_adoc).to include("`#{row.name}`")
      expect(described_class.to_adoc).to include(row.clause)
    end
    described_class::EXTENSIONS.each do |row|
      expect(described_class.to_adoc).to include("`#{row.name}`")
    end
  end
end

MATRIX_EXAMPLES = {
  "ABS" => [[-3], 3, -3],
  "ACOS" => [[1.0], 0.0, 1.0],
  "ASIN" => [[0.0], 0.0, 1.0],
  "ATAN" => [[1.0, 1.0], Math::PI / 4, 0.0],
  "BLENGTH" => [[Expressir::Eval::Values::Binary.new(bits: "01010010")], 8, 0],
  "COS" => [[0.0], 1.0, 0.0],
  "EXISTS" => [[5],
               Expressir::Eval::Values::Logical.true_value,
               Expressir::Eval::Values::Logical.false_value],
  "EXP" => [[0.0], 1.0, 0.0],
  "FORMAT" => [[10, "+7I"], "    +10", "+10"],
  "HIBOUND" => [[Expressir::Eval::Values::Aggregate.of(
    :list, [1, 2, 3],
    bounds: Expressir::Eval::Values::Bounds.new(low: 1, high: 5)
  )], 5, 3],
  "HIINDEX" => [[Expressir::Eval::Values::Aggregate.of(:list, [1, 2, 3])], 3, 0],
  "LENGTH" => [["abc"], 3, 0],
  "LOBOUND" => [[Expressir::Eval::Values::Aggregate.of(
    :list, [1, 2, 3],
    bounds: Expressir::Eval::Values::Bounds.new(low: 2, high: 5)
  )], 2, 0],
  "LOG" => [[Math::E], 1.0, 0.0],
  "LOG2" => [[8.0], 3.0, 0.0],
  "LOG10" => [[100.0], 2.0, 0.0],
  "LOINDEX" => [[Expressir::Eval::Values::Aggregate.of(:list, [1, 2, 3])], 1, 0],
  "NVL" => [[Expressir::Eval::Values::INDETERMINATE, 7], 7,
            Expressir::Eval::Values::INDETERMINATE],
  "ODD" => [[3],
            Expressir::Eval::Values::Logical.true_value,
            Expressir::Eval::Values::Logical.false_value],
  "ROLESOF" => [[5], Expressir::Eval::Values::Aggregate.of(:set, []),
                Expressir::Eval::Values::Aggregate.of(:set, ["x"])],
  "SIN" => [[0.0], 0.0, 1.0],
  "SIZEOF" => [[Expressir::Eval::Values::Aggregate.of(
    :array, [9, 9],
    bounds: Expressir::Eval::Values::Bounds.new(low: 1, high: 4)
  )], 4, 2],
  "SQRT" => [[9.0], 3.0, 2.0],
  "TAN" => [[0.0], 0.0, 1.0],
  "TYPEOF" => [[Expressir::Eval::Values::Instance.new(
    id: 1,
    record: Expressir::P21::Record.new(keyword: "thing", params: []),
  )],
               Expressir::Eval::Values::Aggregate.of(:set, ["THING"]),
               Expressir::Eval::Values::Aggregate.of(:set, [])],
  "USEDIN" => [[Expressir::Eval::Values::INDETERMINATE, ""],
               Expressir::Eval::Values::Aggregate.of(:bag, []),
               Expressir::Eval::Values::Aggregate.of(:bag, ["x"])],
  "VALUE" => [["42"], 42, "42"],
  "VALUE_IN" => [[Expressir::Eval::Values::Aggregate.of(:list, [1, 2, 3]), 2],
                 Expressir::Eval::Values::Logical.true_value,
                 Expressir::Eval::Values::Logical.false_value],
  "VALUE_UNIQUE" => [[Expressir::Eval::Values::Aggregate.of(:list, [1, 2, 3])],
                     Expressir::Eval::Values::Logical.true_value,
                     Expressir::Eval::Values::Logical.false_value],
}.freeze

PROCEDURE_EXAMPLES = {
  "INSERT" => {
    probe: "insert_probe",
    input: [1, 2, 3],
    expected: [1, 9, 2, 3],
    mutation: [9, 1, 2, 3],
  },
  "REMOVE" => {
    probe: "remove_probe",
    input: [1, 2, 3],
    expected: [1, 3],
    mutation: [2, 3],
  },
}.freeze
