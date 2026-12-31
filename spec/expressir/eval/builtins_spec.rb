# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "expressir/eval"

# Issue #1005: ISO 10303-11 built-in coverage. Clause 14 constants,
# clause 15 functions and clause 16 procedures, tested against the
# clause definitions and examples (Tables 20 and 22 for FORMAT).
RSpec.describe Expressir::Eval::Builtins do
  let(:schema) do
    Expressir::Express::Parser.from_exp("SCHEMA eval_builtins; END_SCHEMA;").schemas.first
  end
  let(:interpreter) { Expressir::Eval::Interpreter.new(schema: schema) }
  let(:indeterminate) { Expressir::Eval::Values::INDETERMINATE }
  let(:true_value) { Expressir::Eval::Values::Logical.true_value }
  let(:false_value) { Expressir::Eval::Values::Logical.false_value }
  let(:unknown_value) { Expressir::Eval::Values::Logical.unknown }

  def call_builtin(name, *args)
    interpreter.call(name, args)
  end

  def list(*elements)
    Expressir::Eval::Values::Aggregate.of(:list, elements)
  end

  def set(*elements)
    Expressir::Eval::Values::Aggregate.of(:set, elements)
  end

  def bag(*elements)
    Expressir::Eval::Values::Aggregate.of(:bag, elements)
  end

  def evaluate(source, bindings: {})
    repository = Expressir::Express::Parser.from_exp(
      "SCHEMA probe; CONSTANT c : INTEGER := #{source}; END_CONSTANT; END_SCHEMA;",
    )
    probe = repository.schemas.first
    environment = Expressir::Eval::Environment.new(schema: probe)
    target = bindings.empty? ? environment : environment.push(bindings)
    Expressir::Eval::Expression.evaluate(probe.constants.first.expression, target)
  end

  describe "clause 14 built-in constants" do
    it "evaluates CONST_E (14.1) and PI (14.4)" do
      expect(evaluate("CONST_E")).to be_within(1e-15).of(Math::E)
      expect(evaluate("PI")).to be_within(1e-15).of(Math::PI)
    end

    it "evaluates TRUE, FALSE, UNKNOWN and ? (14.2, 14.3, 14.6, 14.7)" do
      expect(evaluate("TRUE")).to eq(true_value)
      expect(evaluate("FALSE")).to eq(false_value)
      expect(evaluate("UNKNOWN")).to eq(unknown_value)
      expect(evaluate("?")).to equal(indeterminate)
    end

    it "binds SELF in an instance context and rejects it outside one (14.5)" do
      expect(evaluate("SELF", bindings: { "self" => 7 })).to eq(7)
      expect { evaluate("SELF") }
        .to raise_error(Expressir::Eval::Error, /SELF requires an instance context/)
    end

    it "treats UNKNOWN and ? in logical operations per 12.4" do
      expect(evaluate("FALSE AND UNKNOWN")).to eq(false_value)
      expect(evaluate("TRUE OR UNKNOWN")).to eq(true_value)
      expect(evaluate("UNKNOWN XOR TRUE")).to eq(unknown_value)
      expect(evaluate("NOT UNKNOWN")).to eq(unknown_value)
      expect(evaluate("? AND TRUE")).to eq(unknown_value)
      expect(evaluate("? AND FALSE")).to eq(false_value)
      expect(evaluate("TRUE OR ?")).to eq(true_value)
      expect(evaluate("NOT ?")).to eq(unknown_value)
    end
  end

  describe "clause 15 arithmetic and string functions" do
    it "evaluates the clause examples" do
      expect(call_builtin("ABS", -10)).to eq(10)
      expect(call_builtin("ABS", -3.5)).to eq(3.5)
      expect(call_builtin("ACOS", 0.3)).to be_within(1e-6).of(1.266103)
      expect(call_builtin("ASIN", 0.3)).to be_within(1e-6).of(0.304692)
      expect(call_builtin("ATAN", -5.5, 3.0)).to be_within(1e-6).of(-1.071449)
      expect(call_builtin("COS", 0.0)).to eq(1.0)
      expect(call_builtin("SIN", 0.0)).to eq(0.0)
      expect(call_builtin("TAN", 0.0)).to eq(0.0)
      expect(call_builtin("EXP", 10)).to be_within(0.01).of(2.202646e4)
      expect(call_builtin("LOG", 4.5)).to be_within(1e-6).of(1.504077)
      expect(call_builtin("LOG2", 8)).to eq(3.0)
      expect(call_builtin("LOG10", 100)).to be_within(1e-12).of(2.0)
      expect(call_builtin("SQRT", 121)).to eq(11.0)
      expect(call_builtin("LENGTH", "abc")).to eq(3)
      expect(call_builtin("ODD", 121)).to eq(true_value)
      expect(call_builtin("ODD", 0)).to eq(false_value)
      expect(call_builtin("ODD", -3)).to eq(true_value)
    end

    it "evaluates ATAN (15.4) as the V1/V2 angle and keeps the extensions" do
      expect(call_builtin("ATAN", 1.0, 1.0)).to be_within(1e-12).of(Math::PI / 4)
      expect(call_builtin("ATAN", 1.0, -1.0)).to be_within(1e-12).of(-Math::PI / 4)
      expect(call_builtin("ATAN", 1.0, 0.0)).to be_within(1e-12).of(Math::PI / 2)
      expect(call_builtin("ATAN", -1.0, 0.0)).to be_within(1e-12).of(-Math::PI / 2)
      expect { call_builtin("ATAN", 0.0, 0.0) }
        .to raise_error(Expressir::Eval::Error, /shall not both be zero/)
      expect(call_builtin("ATAN", 1.0)).to be_within(1e-12).of(Math::PI / 4)
      expect(call_builtin("ATAN2", 1.0, -1.0))
        .to be_within(1e-12).of(3 * Math::PI / 4)
    end

    it "returns indeterminate for TAN at odd multiples of pi/2 (15.24)" do
      expect(call_builtin("TAN", Math::PI / 2)).to equal(indeterminate)
      expect(call_builtin("TAN", 3 * Math::PI / 2)).to equal(indeterminate)
    end

    it "enforces the clause conditions" do
      expect { call_builtin("ACOS", 1.5) }
        .to raise_error(Expressir::Eval::Error, /15\.2/)
      expect { call_builtin("ACOS", -1.5) }
        .to raise_error(Expressir::Eval::Error, /15\.2/)
      expect { call_builtin("ASIN", 1.5) }
        .to raise_error(Expressir::Eval::Error, /15\.3/)
      expect { call_builtin("LOG", 0) }
        .to raise_error(Expressir::Eval::Error, /V > 0\.0 violated \(15\.14\)/)
      expect { call_builtin("LOG2", -1) }
        .to raise_error(Expressir::Eval::Error, /15\.15/)
      expect { call_builtin("LOG10", 0) }
        .to raise_error(Expressir::Eval::Error, /15\.16/)
      expect { call_builtin("SQRT", -1) }
        .to raise_error(Expressir::Eval::Error, /V >= 0\.0 violated \(15\.23\)/)
    end

    it "counts bits with BLENGTH (15.5) from a parsed binary literal" do
      binary = Expressir::Eval::Values::Binary.new(bits: "0101")
      expect(call_builtin("BLENGTH", binary)).to eq(4)
      expect(evaluate("BLENGTH(%01010010)")).to eq(8)
    end

    it "counts the bits of a Part 21 binary attribute (hex digits)" do
      bin_schema = Expressir::Express::Parser.from_exp(<<~EXPRESS).schemas.first
        SCHEMA bin_probe;
          ENTITY holder;
            b : BINARY;
          END_ENTITY;
          FUNCTION bits_of(h : holder) : INTEGER;
            RETURN (BLENGTH(h.b));
          END_FUNCTION;
        END_SCHEMA;
      EXPRESS
      population = Expressir::P21::Parser.parse(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_DESCRIPTION((''),'2;1');
        FILE_NAME('','','','','','','');
        FILE_SCHEMA(('BIN_PROBE'));
        ENDSEC;
        DATA;
        #1=HOLDER("52");
        ENDSEC;
        END-ISO-10303-21;
      P21
      instance = Expressir::Eval::Values::Instance.new(
        id: "1", record: population.instances["#1"],
      )
      bin_interpreter = Expressir::Eval::Interpreter.new(schema: bin_schema,
                                                         population: population)
      expect(bin_interpreter.call("bits_of", [instance])).to eq(8)
    end
  end

  describe "clause 15.9 FORMAT" do
    it "matches the Table 20 symbolic examples (15.9.1)" do
      expect(call_builtin("FORMAT", 10, "+7I")).to eq("    +10")
      expect(call_builtin("FORMAT", 10, "+07I")).to eq("+000010")
      expect(call_builtin("FORMAT", 10, "10.3E")).to eq(" 1.000E+01")
      expect(call_builtin("FORMAT", 123.456789, "8.2F")).to eq("  123.46")
      expect(call_builtin("FORMAT", 123.456789, "8.2E")).to eq("1.23E+02")
      expect(call_builtin("FORMAT", 123.456789, "08.2E")).to eq("0.12E+02")
      expect(call_builtin("FORMAT", 9.876e123, "8.2E")).to eq("9.88E+123")
      expect(call_builtin("FORMAT", 32.777, "6I")).to eq("    33")
    end

    it "pads signs and zeros per 15.9.1" do
      expect(call_builtin("FORMAT", -10, "7I")).to eq("    -10")
      expect(call_builtin("FORMAT", 10, "07I")).to eq("0000010")
      expect(call_builtin("FORMAT", -10, "07I")).to eq("-000010")
      expect(call_builtin("FORMAT", 0, "+7I")).to eq("      0")
      expect(call_builtin("FORMAT", 0, "+07I")).to eq(" 000000")
      expect(call_builtin("FORMAT", 123.456789, "08.2F")).to eq("00123.46")
      expect(call_builtin("FORMAT", 1.5, "+10.1E")).to eq("  +1.5E+00")
    end

    it "matches the Table 22 picture examples (15.9.2)" do
      expect(call_builtin("FORMAT", 10, "###")).to eq(" 10")
      expect(call_builtin("FORMAT", 10, "(###)")).to eq(" 10 ")
      expect(call_builtin("FORMAT", -10, "(###)")).to eq("( 10)")
      expect(call_builtin("FORMAT", 7123.456, "###,###.##"))
        .to eq("  7,123.46")
      expect(call_builtin("FORMAT", 7123.456, "###.###,##"))
        .to eq("  7.123,46")
    end

    it "formats picture sign positions and decimals" do
      expect(call_builtin("FORMAT", 10, "+###")).to eq("+ 10")
      expect(call_builtin("FORMAT", -10, "+###")).to eq("- 10")
      expect(call_builtin("FORMAT", 3.5, "###.##")).to eq("  3.50")
      expect(call_builtin("FORMAT", 7.9, "##")).to eq(" 8")
    end

    it "uses the standard representation for an empty format (15.9.3)" do
      expect(call_builtin("FORMAT", 42, "")).to eq("     42")
      expect(call_builtin("FORMAT", -42, "")).to eq("    -42")
      expect(call_builtin("FORMAT", 1.5, "")).to eq("   1.5E+00")
      expect(call_builtin("FORMAT", -1.5, "")).to eq("  -1.5E+00")
    end

    it "enforces the symbolic format conditions (15.9.1)" do
      expect { call_builtin("FORMAT", 10, "5.2I") }
        .to raise_error(Expressir::Eval::Error, /I format shall not specify decimals/)
      expect { call_builtin("FORMAT", 10, "1I") }
        .to raise_error(Expressir::Eval::Error, /I width shall be at least two/)
      expect { call_builtin("FORMAT", 10, "3F") }
        .to raise_error(Expressir::Eval::Error, /F width shall be at least four/)
      expect { call_builtin("FORMAT", 10, "5.0F") }
        .to raise_error(Expressir::Eval::Error, /F decimals shall be at least one/)
      expect { call_builtin("FORMAT", 10, "10E") }
        .to raise_error(Expressir::Eval::Error, /E format requires decimals/)
      expect { call_builtin("FORMAT", 10, "5.1E") }
        .to raise_error(Expressir::Eval::Error, /E width shall be at least seven/)
      expect { call_builtin("FORMAT", 10, "6.0E") }
        .to raise_error(Expressir::Eval::Error, /E decimals shall be at least one/)
    end

    it "evaluates FORMAT from an EXPRESS expression" do
      expect(evaluate("FORMAT(123.456789, '8.2F')")).to eq("  123.46")
    end
  end

  describe "clause 15.7 EXISTS, 15.18 NVL and 15.27 VALUE" do
    it "tests whether a value exists (15.7)" do
      expect(call_builtin("EXISTS", 5)).to eq(true_value)
      expect(call_builtin("EXISTS", unknown_value)).to eq(true_value)
      expect(call_builtin("EXISTS", indeterminate)).to eq(false_value)
      expect(call_builtin("EXISTS", nil)).to eq(false_value)
    end

    it "substitutes indeterminate with NVL (15.18)" do
      expect(call_builtin("NVL", indeterminate, 7)).to eq(7)
      expect(call_builtin("NVL", 3, 7)).to eq(3)
      expect(call_builtin("NVL", indeterminate, indeterminate)).to equal(indeterminate)
    end

    it "parses integer and real literals with VALUE (15.27)" do
      expect(call_builtin("VALUE", "1.234")).to eq(1.234)
      expect(call_builtin("VALUE", "20")).to eq(20)
      expect(call_builtin("VALUE", "20")).to be_an(Integer)
      expect(call_builtin("VALUE", "1.E6")).to eq(1_000_000.0)
      expect(call_builtin("VALUE", "1.")).to eq(1.0)
      expect(call_builtin("VALUE", "3.5e-5")).to eq(3.5e-5)
    end

    it "returns indeterminate for strings that are not literals (15.27)" do
      ["abc", "", "1e10", ".001", "+20", "-20", " 42"].each do |text|
        expect(call_builtin("VALUE", text))
          .to equal(indeterminate), "VALUE(#{text.inspect})"
      end
    end
  end

  describe "clause 15.28 VALUE_IN and 15.29 VALUE_UNIQUE" do
    it "tests membership with the aggregate first (15.28)" do
      expect(call_builtin("VALUE_IN", list(1, 2, 3), 2)).to eq(true_value)
      expect(call_builtin("VALUE_IN", list(1, 2, 3), 9)).to eq(false_value)
      expect(call_builtin("VALUE_IN", set(1, 2), 1)).to eq(true_value)
    end

    it "returns unknown for indeterminate VALUE_IN operands or elements (15.28)" do
      expect(call_builtin("VALUE_IN", indeterminate, 2)).to eq(unknown_value)
      expect(call_builtin("VALUE_IN", list(1, 2), indeterminate))
        .to eq(unknown_value)
      expect(call_builtin("VALUE_IN", list(1, indeterminate), 9))
        .to eq(unknown_value)
      expect(call_builtin("VALUE_IN", list(1, indeterminate), 1))
        .to eq(true_value)
    end

    it "detects duplicate values with VALUE_UNIQUE (15.29)" do
      expect(call_builtin("VALUE_UNIQUE", list(1, 2, 3))).to eq(true_value)
      expect(call_builtin("VALUE_UNIQUE", list(1, 2, 1))).to eq(false_value)
      expect(call_builtin("VALUE_UNIQUE", set(1, 2))).to eq(true_value)
      expect(call_builtin("VALUE_UNIQUE", list(list(1, 2), list(1, 2))))
        .to eq(false_value)
    end

    it "returns unknown for indeterminate VALUE_UNIQUE operands or elements (15.29)" do
      expect(call_builtin("VALUE_UNIQUE", indeterminate)).to eq(unknown_value)
      expect(call_builtin("VALUE_UNIQUE", list(1, indeterminate)))
        .to eq(unknown_value)
      expect(call_builtin("VALUE_UNIQUE", list(indeterminate, indeterminate)))
        .to eq(unknown_value)
      expect(call_builtin("VALUE_UNIQUE", list(1, 1, indeterminate)))
        .to eq(false_value)
    end
  end

  describe "clause 15 aggregate functions" do
    def bounded(kind, elements, low, high)
      Expressir::Eval::Values::Aggregate.of(
        kind, elements,
        bounds: Expressir::Eval::Values::Bounds.new(low: low, high: high)
      )
    end

    it "answers HIINDEX, LOINDEX and SIZEOF over element counts (15.11, 15.17, 15.22)" do
      aggregate = list(1, 2, 3)
      expect(call_builtin("HIINDEX", aggregate)).to eq(3)
      expect(call_builtin("LOINDEX", aggregate)).to eq(1)
      expect(call_builtin("SIZEOF", aggregate)).to eq(3)
      expect(call_builtin("SIZEOF", bag(1, 1))).to eq(2)
      expect(call_builtin("SIZEOF", set)).to eq(0)
      expect(call_builtin("HIINDEX", bounded(:set, [1, 2, 3], 2, 4))).to eq(3)
      expect(call_builtin("LOINDEX", bounded(:set, [1, 2, 3], 2, 4))).to eq(1)
    end

    it "answers HIBOUND and LOBOUND over declared bounds (15.10, 15.13)" do
      expect(call_builtin("HIBOUND", bounded(:list, [1, 2, 3], 1, 5))).to eq(5)
      expect(call_builtin("LOBOUND", bounded(:list, [1, 2, 3], 1, 5))).to eq(1)
      expect(call_builtin("HIBOUND", bounded(:set, [1, 2], 2, 4))).to eq(4)
      expect(call_builtin("LOBOUND", bounded(:set, [1, 2], 2, 4))).to eq(2)
      expect(call_builtin("HIBOUND", bounded(:bag, [], 3, 9))).to eq(9)
      expect(call_builtin("LOBOUND", bounded(:bag, [], 3, 9))).to eq(3)
    end

    it "returns indeterminate for an unbounded LIST/SET/BAG upper bound (15.10, 8.2.2)" do
      unbounded = Expressir::Eval::Values::Aggregate.of(
        :list, [1, 2, 3],
        bounds: Expressir::Eval::Values::Bounds.new(low: 0, high: nil)
      )
      expect(call_builtin("HIBOUND", unbounded)).to equal(indeterminate)
      expect(call_builtin("LOBOUND", unbounded)).to eq(0)
      # No declared bounds at all: the implicit [0:?] limits of 8.2.2.
      expect(call_builtin("HIBOUND", list(1, 2, 3))).to equal(indeterminate)
      expect(call_builtin("LOBOUND", list(1, 2, 3))).to eq(0)
      expect(call_builtin("HIBOUND", set(1))).to equal(indeterminate)
      expect(call_builtin("LOBOUND", set(1))).to eq(0)
      expect(call_builtin("HIBOUND", bag(1))).to equal(indeterminate)
      expect(call_builtin("LOBOUND", bag(1))).to eq(0)
    end

    it "answers ARRAY bounds by declared index (15.10, 15.11, 15.13, 15.17, 15.22)" do
      array = bounded(:array, [1, 2, 3], -3, 19)
      expect(call_builtin("HIBOUND", array)).to eq(19)
      expect(call_builtin("HIINDEX", array)).to eq(19)
      expect(call_builtin("LOBOUND", array)).to eq(-3)
      expect(call_builtin("LOINDEX", array)).to eq(-3)
      expect(call_builtin("SIZEOF", array)).to eq(23)
    end

    it "returns indeterminate for an ARRAY with unknown declared bounds" do
      array = Expressir::Eval::Values::Aggregate.of(:array, [])
      %w[HIBOUND HIINDEX LOBOUND LOINDEX SIZEOF].each do |name|
        expect(call_builtin(name, array)).to equal(indeterminate), name
      end
    end

    it "rejects non-aggregate arguments" do
      expect { call_builtin("SIZEOF", 5) }
        .to raise_error(Expressir::Eval::Error, /expected an aggregate/)
      expect { call_builtin("HIINDEX", 5) }
        .to raise_error(Expressir::Eval::Error, /expected an aggregate/)
      expect { call_builtin("HIBOUND", 5) }
        .to raise_error(Expressir::Eval::Error, /expected an aggregate/)
      expect { call_builtin("LOINDEX", 5) }
        .to raise_error(Expressir::Eval::Error, /expected an aggregate/)
      expect { call_builtin("LOBOUND", 5) }
        .to raise_error(Expressir::Eval::Error, /expected an aggregate/)
    end
  end

  describe "clause 15.25 TYPEOF" do
    it "names simple and aggregation data types" do
      expect(call_builtin("TYPEOF", 5).elements)
        .to contain_exactly("INTEGER", "NUMBER")
      expect(call_builtin("TYPEOF", 5.0).elements)
        .to contain_exactly("REAL", "NUMBER")
      expect(call_builtin("TYPEOF", "x").elements).to contain_exactly("STRING")
      binary = Expressir::Eval::Values::Binary.new(bits: "01")
      expect(call_builtin("TYPEOF", binary).elements)
        .to contain_exactly("BINARY")
      expect(call_builtin("TYPEOF", true_value).elements)
        .to contain_exactly("BOOLEAN", "LOGICAL")
      expect(call_builtin("TYPEOF", unknown_value).elements)
        .to contain_exactly("LOGICAL")
      expect(call_builtin("TYPEOF", list(1)).elements).to contain_exactly("LIST")
      expect(call_builtin("TYPEOF", set(1)).elements).to contain_exactly("SET")
      expect(call_builtin("TYPEOF", bag(1)).elements).to contain_exactly("BAG")
      array = Expressir::Eval::Values::Aggregate.of(:array, [])
      expect(call_builtin("TYPEOF", array).elements).to contain_exactly("ARRAY")
      expect(call_builtin("TYPEOF", indeterminate).elements).to eq([])
      ghost = Expressir::Eval::Values::Instance.new(
        id: "9",
        record: Expressir::P21::Record.new(keyword: "ghost", params: []),
      )
      expect(call_builtin("TYPEOF", ghost).elements)
        .to contain_exactly("GHOST")
    end

    it "types entity instances with supertype closure, SELECTs and enumerations (15.25)" do
      type_schema = Expressir::Express::Parser.from_exp(<<~EXPRESS).schemas.first
        SCHEMA type_probe;
          ENTITY base;
            x : INTEGER;
          END_ENTITY;
          ENTITY sub SUBTYPE OF (base);
            y : INTEGER;
          END_ENTITY;
          TYPE sel = SELECT (sub);
          END_TYPE;
          TYPE alias_sub = sub;
          END_TYPE;
          TYPE alias_sel = SELECT (alias_sub);
          END_TYPE;
          TYPE color = ENUMERATION OF (red, green);
          END_TYPE;
        END_SCHEMA;
      EXPRESS
      type_interpreter = Expressir::Eval::Interpreter.new(schema: type_schema)
      instance = Expressir::Eval::Values::Instance.new(
        id: "1",
        record: Expressir::P21::Record.new(keyword: "sub", params: [1, 2]),
      )
      expect(type_interpreter.call("TYPEOF", [instance]).elements).to contain_exactly(
        "SUB", "TYPE_PROBE.SUB", "BASE", "TYPE_PROBE.BASE",
        "SEL", "TYPE_PROBE.SEL", "ALIAS_SEL", "TYPE_PROBE.ALIAS_SEL"
      )
      enum = Expressir::Eval::Values::Enumeration.new(type: "color",
                                                      item: "red")
      expect(type_interpreter.call("TYPEOF", [enum]).elements)
        .to contain_exactly("COLOR", "TYPE_PROBE.COLOR")
    end
  end

  describe "clause 15.20 ROLESOF and 15.26 USEDIN" do
    let(:population_schema) do
      Expressir::Express::Parser.from_exp(
        File.read(Expressir.root_path.join("spec/fixtures/eval/population.exp")),
      ).schemas.first
    end
    let(:population) do
      Expressir::P21::Parser.parse(
        File.read(Expressir.root_path.join("spec/fixtures/eval/population.p21")),
      )
    end
    let(:population_interpreter) do
      Expressir::Eval::Interpreter.new(schema: population_schema,
                                       population: population)
    end

    def population_instance(id)
      Expressir::Eval::Values::Instance.new(
        id: id, record: population.instances["##{id}"],
      )
    end

    it "reports the qualified roles an instance plays (15.20)" do
      expect(population_interpreter.call("ROLESOF", [population_instance("1")])
        .elements).to eq(["EVAL_POP.EDGE.FROM_NODE"])
      expect(population_interpreter.call("ROLESOF", [population_instance("2")])
        .elements).to eq(["EVAL_POP.EDGE.TO_NODE"])
      expect(population_interpreter.call("ROLESOF", [population_instance("10")])
        .elements).to eq(["EVAL_POP.GRAPH.EDGES"])
      expect(population_interpreter.call("ROLESOF", [population_instance("20")])
        .elements).to eq([])
      expect(population_interpreter.call("ROLESOF", [5]).elements).to eq([])
      expect(population_interpreter.call("ROLESOF", [indeterminate]).elements)
        .to eq([])
    end

    it "filters USEDIN by role and reports every usage for an empty role (15.26)" do
      one = population_instance("1")
      expect(population_interpreter.call("USEDIN", [one, "EVAL_POP.EDGE.FROM_NODE"])
        .elements.map(&:id)).to eq(["10"])
      expect(population_interpreter.call("USEDIN", [one, "EVAL_POP.EDGE.TO_NODE"])
        .elements).to eq([])
      expect(population_interpreter.call("USEDIN", [one, ""]).elements.map(&:id))
        .to eq(["10"])
      graph = population_instance("10")
      expect(population_interpreter.call("USEDIN", [graph, "EVAL_POP.GRAPH.EDGES"])
        .elements.map(&:id)).to eq(["20"])
      expect(population_interpreter.call("USEDIN", [indeterminate, ""]).elements)
        .to eq([])
      expect(population_interpreter.call("USEDIN", [one, indeterminate]).elements)
        .to eq([])
    end

    it "attributes an inherited attribute role to its declaring entity" do
      role_schema = Expressir::Express::Parser.from_exp(<<~EXPRESS).schemas.first
        SCHEMA role_probe;
          ENTITY node;
            label : STRING;
          END_ENTITY;
          ENTITY base;
            link : node;
          END_ENTITY;
          ENTITY child SUBTYPE OF (base);
            n : INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
      role_population = Expressir::P21::Parser.parse(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_DESCRIPTION((''),'2;1');
        FILE_NAME('','','','','','','');
        FILE_SCHEMA(('ROLE_PROBE'));
        ENDSEC;
        DATA;
        #1=NODE('a');
        #2=CHILD(#1, 7);
        ENDSEC;
        END-ISO-10303-21;
      P21
      role_interpreter = Expressir::Eval::Interpreter.new(
        schema: role_schema, population: role_population,
      )
      node = Expressir::Eval::Values::Instance.new(
        id: "1", record: role_population.instances["#1"],
      )
      expect(role_interpreter.call("ROLESOF", [node]).elements)
        .to eq(["ROLE_PROBE.BASE.LINK"])
      expect(role_interpreter.call("USEDIN", [node, "ROLE_PROBE.BASE.LINK"])
        .elements.map(&:id)).to eq(["2"])
      expect(role_interpreter.call("USEDIN", [node, "ROLE_PROBE.CHILD.LINK"])
        .elements).to eq([])
    end
  end

  describe "indeterminate (?) parameter propagation (clauses 15/16 preambles)" do
    it "returns ? for the functions whose clauses do not special-case it" do
      [
        ["ABS", [indeterminate]],
        ["ACOS", [indeterminate]],
        ["ASIN", [indeterminate]],
        ["ATAN", [indeterminate, 1.0]],
        ["ATAN", [1.0, indeterminate]],
        ["BLENGTH", [indeterminate]],
        ["COS", [indeterminate]],
        ["EXP", [indeterminate]],
        ["FORMAT", [indeterminate, "7I"]],
        ["FORMAT", [1, indeterminate]],
        ["HIBOUND", [indeterminate]],
        ["HIINDEX", [indeterminate]],
        ["LENGTH", [indeterminate]],
        ["LOBOUND", [indeterminate]],
        ["LOG", [indeterminate]],
        ["LOG2", [indeterminate]],
        ["LOG10", [indeterminate]],
        ["LOINDEX", [indeterminate]],
        ["ODD", [indeterminate]],
        ["SIN", [indeterminate]],
        ["SIZEOF", [indeterminate]],
        ["SQRT", [indeterminate]],
        ["TAN", [indeterminate]],
        ["VALUE", [indeterminate]],
      ].each do |name, args|
        expect(interpreter.call(name, args))
          .to equal(indeterminate), "#{name} with ?"
      end
    end

    it "applies the clause-specific ? results" do
      expect(interpreter.call("EXISTS", [indeterminate])).to eq(false_value)
      expect(interpreter.call("NVL", [indeterminate, 7])).to eq(7)
      expect(interpreter.call("ROLESOF", [indeterminate])).to eq(set)
      expect(interpreter.call("TYPEOF", [indeterminate])).to eq(set)
      expect(interpreter.call("USEDIN", [indeterminate, ""])).to eq(bag)
      expect(interpreter.call("VALUE_IN", [indeterminate, 1]))
        .to eq(unknown_value)
      expect(interpreter.call("VALUE_UNIQUE", [indeterminate]))
        .to eq(unknown_value)
    end
  end

  describe "clause 16 built-in procedures INSERT and REMOVE" do
    let(:procedure_schema) do
      Expressir::Express::Parser.from_exp(<<~EXPRESS).schemas.first
        SCHEMA proc_probe;
          PROCEDURE noop;
          END_PROCEDURE;

          FUNCTION insert_first(xs : LIST OF INTEGER) : LIST OF INTEGER;
            LOCAL
              work : LIST OF INTEGER := xs;
            END_LOCAL;
            INSERT(work, 9, 0);
            RETURN (work);
          END_FUNCTION;

          FUNCTION insert_middle(xs : LIST OF INTEGER) : LIST OF INTEGER;
            LOCAL
              work : LIST OF INTEGER := xs;
            END_LOCAL;
            INSERT(work, 9, 1);
            RETURN (work);
          END_FUNCTION;

          FUNCTION insert_last(xs : LIST OF INTEGER) : LIST OF INTEGER;
            LOCAL
              work : LIST OF INTEGER := xs;
            END_LOCAL;
            INSERT(work, 9, SIZEOF(work));
            RETURN (work);
          END_FUNCTION;

          FUNCTION insert_ind_element(xs : LIST OF INTEGER) : LIST OF INTEGER;
            LOCAL
              work : LIST OF INTEGER := xs;
            END_LOCAL;
            INSERT(work, ?, 1);
            RETURN (work);
          END_FUNCTION;

          FUNCTION insert_ind_position(xs : LIST OF INTEGER) : LIST OF INTEGER;
            LOCAL
              work : LIST OF INTEGER := xs;
            END_LOCAL;
            INSERT(work, 9, ?);
            RETURN (work);
          END_FUNCTION;

          FUNCTION insert_negative(xs : LIST OF INTEGER) : LIST OF INTEGER;
            LOCAL
              work : LIST OF INTEGER := xs;
            END_LOCAL;
            INSERT(work, 9, -1);
            RETURN (work);
          END_FUNCTION;

          FUNCTION insert_past_end(xs : LIST OF INTEGER) : LIST OF INTEGER;
            LOCAL
              work : LIST OF INTEGER := xs;
            END_LOCAL;
            INSERT(work, 9, 4);
            RETURN (work);
          END_FUNCTION;

          FUNCTION insert_non_variable : LIST OF INTEGER;
            INSERT([1, 2], 9, 0);
            RETURN ([1]);
          END_FUNCTION;

          FUNCTION insert_bad_arity(xs : LIST OF INTEGER) : LIST OF INTEGER;
            LOCAL
              work : LIST OF INTEGER := xs;
            END_LOCAL;
            INSERT(work, 9);
            RETURN (work);
          END_FUNCTION;

          FUNCTION insert_non_list(x : INTEGER) : INTEGER;
            LOCAL
              work : INTEGER := x;
            END_LOCAL;
            INSERT(work, 9, 0);
            RETURN (work);
          END_FUNCTION;

          FUNCTION insert_real_position(xs : LIST OF INTEGER) : LIST OF INTEGER;
            LOCAL
              work : LIST OF INTEGER := xs;
            END_LOCAL;
            INSERT(work, 9, 1.5);
            RETURN (work);
          END_FUNCTION;

          FUNCTION insert_parameter_var(xs : LIST OF INTEGER) : LIST OF INTEGER;
            INSERT(xs, 9, 0);
            RETURN (xs);
          END_FUNCTION;

          FUNCTION remove_first(xs : LIST OF INTEGER) : LIST OF INTEGER;
            LOCAL
              work : LIST OF INTEGER := xs;
            END_LOCAL;
            REMOVE(work, 1);
            RETURN (work);
          END_FUNCTION;

          FUNCTION remove_middle(xs : LIST OF INTEGER) : LIST OF INTEGER;
            LOCAL
              work : LIST OF INTEGER := xs;
            END_LOCAL;
            REMOVE(work, 2);
            RETURN (work);
          END_FUNCTION;

          FUNCTION remove_last(xs : LIST OF INTEGER) : LIST OF INTEGER;
            LOCAL
              work : LIST OF INTEGER := xs;
            END_LOCAL;
            REMOVE(work, SIZEOF(work));
            RETURN (work);
          END_FUNCTION;

          FUNCTION remove_ind_position(xs : LIST OF INTEGER) : LIST OF INTEGER;
            LOCAL
              work : LIST OF INTEGER := xs;
            END_LOCAL;
            REMOVE(work, ?);
            RETURN (work);
          END_FUNCTION;

          FUNCTION remove_zero(xs : LIST OF INTEGER) : LIST OF INTEGER;
            LOCAL
              work : LIST OF INTEGER := xs;
            END_LOCAL;
            REMOVE(work, 0);
            RETURN (work);
          END_FUNCTION;

          FUNCTION remove_past_end(xs : LIST OF INTEGER) : LIST OF INTEGER;
            LOCAL
              work : LIST OF INTEGER := xs;
            END_LOCAL;
            REMOVE(work, 4);
            RETURN (work);
          END_FUNCTION;

          FUNCTION remove_non_variable : INTEGER;
            REMOVE([1, 2], 1);
            RETURN (1);
          END_FUNCTION;

          FUNCTION remove_non_list(x : INTEGER) : INTEGER;
            LOCAL
              work : INTEGER := x;
            END_LOCAL;
            REMOVE(work, 1);
            RETURN (work);
          END_FUNCTION;

          FUNCTION call_noop : INTEGER;
            noop;
            RETURN (1);
          END_FUNCTION;
        END_SCHEMA;
      EXPRESS
    end
    let(:procedure_interpreter) do
      Expressir::Eval::Interpreter.new(schema: procedure_schema)
    end
    let(:input) { list(1, 2, 3) }

    def procedure_call(name, argument: input)
      procedure_interpreter.call(name, [argument])
    end

    it "inserts at 0, inside and at SIZEOF (16.1)" do
      expect(procedure_call("insert_first")).to eq(list(9, 1, 2, 3))
      expect(procedure_call("insert_middle")).to eq(list(1, 9, 2, 3))
      expect(procedure_call("insert_last")).to eq(list(1, 2, 3, 9))
    end

    it "removes at first, middle and last positions (16.2)" do
      expect(procedure_call("remove_first")).to eq(list(2, 3))
      expect(procedure_call("remove_middle")).to eq(list(1, 3))
      expect(procedure_call("remove_last")).to eq(list(1, 2))
    end

    it "rebinds the VAR variable, including a function parameter" do
      expect(procedure_call("insert_parameter_var")).to eq(list(9, 1, 2, 3))
    end

    it "does not perform the procedure on an indeterminate parameter (16 preamble)" do
      expect(procedure_call("insert_ind_element")).to eq(input)
      expect(procedure_call("insert_ind_position")).to eq(input)
      expect(procedure_call("remove_ind_position")).to eq(input)
    end

    it "enforces the position conditions 0 <= P <= SIZEOF (16.1)" do
      expect { procedure_call("insert_negative") }
        .to raise_error(Expressir::Eval::Error, /0 <= P <= SIZEOF\(L\) violated \(16\.1\)/)
      expect { procedure_call("insert_past_end") }
        .to raise_error(Expressir::Eval::Error, /0 <= P <= SIZEOF\(L\) violated \(16\.1\)/)
    end

    it "enforces the position conditions 1 <= P <= SIZEOF (16.2)" do
      expect { procedure_call("remove_zero") }
        .to raise_error(Expressir::Eval::Error, /1 <= P <= SIZEOF\(L\) violated \(16\.2\)/)
      expect { procedure_call("remove_past_end") }
        .to raise_error(Expressir::Eval::Error, /1 <= P <= SIZEOF\(L\) violated \(16\.2\)/)
    end

    it "rejects non-list and non-variable operands" do
      expect { procedure_call("insert_non_variable") }
        .to raise_error(Expressir::Eval::Error, /first argument shall be a variable/)
      expect { procedure_call("insert_non_list", argument: 5) }
        .to raise_error(Expressir::Eval::Error, /L shall be a LIST/)
      expect { procedure_call("insert_real_position") }
        .to raise_error(Expressir::Eval::Error, /expected INTEGER.*16\.1/)
      expect { procedure_call("insert_bad_arity") }
        .to raise_error(Expressir::Eval::Error, /expects 3 argument\(s\), got 2/)
      expect { procedure_call("remove_non_variable") }
        .to raise_error(Expressir::Eval::Error, /first argument shall be a variable/)
      expect { procedure_call("remove_non_list", argument: 5) }
        .to raise_error(Expressir::Eval::Error, /L shall be a LIST/)
    end

    it "evaluates a user-defined procedure call (13.8)" do
      expect(procedure_interpreter.call("call_noop", [])).to eq(1)
    end
  end

  describe "argument errors" do
    it "raises Eval::Error for wrong argument counts and types" do
      expect { call_builtin("ABS") }
        .to raise_error(Expressir::Eval::Error, /expects 1 argument/)
      expect { call_builtin("VALUE_IN", 2, list(1, 2)) }
        .to raise_error(Expressir::Eval::Error, /expected an aggregate/)
      expect { call_builtin("VALUE_UNIQUE", 2) }
        .to raise_error(Expressir::Eval::Error, /expected an aggregate/)
      expect { call_builtin("LENGTH", 5) }
        .to raise_error(Expressir::Eval::Error, /expected STRING/)
      expect { call_builtin("BLENGTH", "x") }
        .to raise_error(Expressir::Eval::Error, /expected BINARY/)
      expect { call_builtin("ODD", 2.5) }
        .to raise_error(Expressir::Eval::Error, /expected INTEGER/)
      expect { call_builtin("FORMAT", 1) }
        .to raise_error(Expressir::Eval::Error, /expects 2 argument/)
      expect { call_builtin("NOPE", []) }
        .to raise_error(Expressir::Eval::Error, /not implemented/)
    end
  end
end
