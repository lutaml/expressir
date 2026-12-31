# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "expressir/eval"

# Issue #1048 residual 2: CONSTANT declarations (ISO 10303-11 9.4;
# scope/visibility 10.3.3; algorithm heads 9.5.1/9.5.2; REFERENCE
# imports 11.2). Constants declared in function/procedure/rule
# algorithm headers and at schema level resolve lazily (declarations
# are acyclic and need not appear in evaluation order) and carry their
# declared type into TYPEOF (15.25).
RSpec.describe Expressir::Eval::Interpreter do
  describe "algorithm-scoped and schema constants (9.4, 9.5.1, 10.3.3)" do
    let(:schema) do
      Expressir::Express::Parser.from_exp(<<~EXPRESS).schemas.first
        SCHEMA const_probe;
          TYPE posint = INTEGER;
          END_TYPE;

          CONSTANT
            later : INTEGER := earlier + 1;
            earlier : INTEGER := 4;
            schema_posint : posint := 3;
          END_CONSTANT;

          FUNCTION schema_constants : INTEGER;
            RETURN (later * 10 + earlier);
          END_FUNCTION;

          FUNCTION schema_posint_types : SET OF STRING;
            RETURN (TYPEOF(schema_posint));
          END_FUNCTION;

          FUNCTION local_constants : INTEGER;
            CONSTANT
              base : INTEGER := 10;
              total : INTEGER := base + five;
              five : INTEGER := 5;
            END_CONSTANT;
            RETURN (total);
          END_FUNCTION;

          FUNCTION local_constant_types : SET OF STRING;
            CONSTANT
              c : posint := 5;
            END_CONSTANT;
            RETURN (TYPEOF(c));
          END_FUNCTION;

          FUNCTION double(n : INTEGER) : INTEGER;
            RETURN (n * 2);
          END_FUNCTION;

          FUNCTION function_in_constant : INTEGER;
            CONSTANT
              c : INTEGER := double(21);
            END_CONSTANT;
            RETURN (c);
          END_FUNCTION;

          FUNCTION constant_sees_formal(n : INTEGER) : INTEGER;
            CONSTANT
              offset : INTEGER := n + 1;
            END_CONSTANT;
            RETURN (offset);
          END_FUNCTION;

          FUNCTION nested_constant_user : INTEGER;
            PROCEDURE read_outer(VAR out : INTEGER);
              out := base;
            END_PROCEDURE;
            CONSTANT
              base : INTEGER := 7;
            END_CONSTANT;
            LOCAL
              result : INTEGER := 0;
            END_LOCAL;
            read_outer(result);
            RETURN (result);
          END_FUNCTION;

          FUNCTION cyclic : INTEGER;
            CONSTANT
              a : INTEGER := b;
              b : INTEGER := a;
            END_CONSTANT;
            RETURN (a);
          END_FUNCTION;

          PROCEDURE bump(VAR n : INTEGER);
            CONSTANT
              step : INTEGER := 3;
            END_CONSTANT;
            n := n + step;
          END_PROCEDURE;

          FUNCTION procedure_constant : INTEGER;
            LOCAL
              v : INTEGER := 1;
            END_LOCAL;
            bump(v);
            RETURN (v);
          END_FUNCTION;
        END_SCHEMA;
      EXPRESS
    end

    let(:interpreter) { described_class.new(schema: schema) }

    it "resolves schema constants out of declaration order (9.4)" do
      expect(interpreter.call("schema_constants", [])).to eq(54)
    end

    it "applies the declared type of a schema constant (9.4, 15.25)" do
      expect(interpreter.call("schema_posint_types", []).elements)
        .to contain_exactly("CONST_PROBE.POSINT", "INTEGER", "NUMBER")
    end

    it "resolves function-local constants in any declaration order (9.4)" do
      expect(interpreter.call("local_constants", [])).to eq(15)
    end

    it "applies the declared type of an algorithm constant (9.4, 15.25)" do
      expect(interpreter.call("local_constant_types", []).elements)
        .to contain_exactly("CONST_PROBE.POSINT", "INTEGER", "NUMBER")
    end

    it "evaluates function calls in constant initializers (9.4, 12.8)" do
      expect(interpreter.call("function_in_constant", [])).to eq(42)
    end

    it "gives constants the enclosing algorithm's scope including formals (10.2, 10.3.3)" do
      expect(interpreter.call("constant_sees_formal", [4])).to eq(5)
    end

    it "resolves procedure-local constants (9.5.2)" do
      expect(interpreter.call("procedure_constant", [])).to eq(4)
    end

    it "lets a nested procedure see the enclosing algorithm's constants (9.5.2, 10.2)" do
      expect(interpreter.call("nested_constant_user", [])).to eq(7)
    end

    it "rejects a cyclic constant declaration (9.4)" do
      expect { interpreter.call("cyclic", []) }
        .to raise_error(Expressir::Eval::Error, /cyclic \(9\.4\)/)
    end
  end

  describe "constants through REFERENCE interfaces (11.2)" do
    let(:exp_file) do
      Expressir::Express::Parser.from_exp(<<~EXPRESS)
        SCHEMA source_const;
          TYPE posint = INTEGER;
          END_TYPE;

          CONSTANT
            answer : INTEGER := 42;
            id_posint : posint := 7;
          END_CONSTANT;
        END_SCHEMA;

        SCHEMA target_const;
          REFERENCE FROM source_const (answer, id_posint, posint AS myposint);

          FUNCTION imported_answer : INTEGER;
            RETURN (answer);
          END_FUNCTION;

          FUNCTION imported_identity : SET OF STRING;
            RETURN (TYPEOF(id_posint));
          END_FUNCTION;
        END_SCHEMA;
      EXPRESS
    end

    let(:schema) { exp_file.schemas[1] }
    let(:interpreter) { described_class.new(schema: schema) }

    it "resolves a REFERENCE'd constant in its declaring schema (9.4, 11.2)" do
      expect(interpreter.call("imported_answer", [])).to eq(42)
    end

    it "reports interface-chained names for REFERENCE'd constant types (11.2, 15.25)" do
      expect(interpreter.call("imported_identity", []).elements)
        .to contain_exactly("TARGET_CONST.MYPOSINT", "SOURCE_CONST.POSINT",
                            "INTEGER", "NUMBER")
    end
  end

  describe "rule-scoped constants (9.4, 9.6, 10.3.3)" do
    let(:rule_schema) do
      Expressir::Express::Parser.from_exp(<<~EXPRESS).schemas.first
        SCHEMA const_rules;
          CONSTANT
            limit : INTEGER := 10;
          END_CONSTANT;

          ENTITY item;
            n : INTEGER;
          WHERE
            within : n <= limit;
          END_ENTITY;

          RULE nonnegative FOR (item);
            CONSTANT
              floor_value : INTEGER := 0;
            END_CONSTANT;
          WHERE
            wr1 : SIZEOF(QUERY(i <* item | i.n < floor_value)) = 0;
          END_RULE;
        END_SCHEMA;
      EXPRESS
    end

    def population_for(body)
      Expressir::P21::Parser.parse(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_DESCRIPTION((''),'2;1');
        FILE_NAME('','','','','','','');
        FILE_SCHEMA(('CONST_RULES'));
        ENDSEC;
        DATA;
        #{body}
        ENDSEC;
        END-ISO-10303-21;
      P21
    end

    it "resolves a schema constant in an entity WHERE rule (9.4, 10.3.3)" do
      population = population_for("#1=ITEM(5);\n#2=ITEM(11);")
      results = Expressir::Eval::Rules.check(population, rule_schema)
      failures = Expressir::Eval::Rules.failures(results)
      expect(failures.map(&:rule_id)).to eq(["within"])
      expect(failures.first.instance).to eq("#2")
    end

    it "resolves a rule CONSTANT inside the rule's WHERE clause (9.4, 9.6)" do
      population = population_for("#1=ITEM(1);\n#2=ITEM(-1);")
      findings = Expressir::Eval::Population.check(rule_schema, population)
      globals = findings.select { |finding| finding.kind == :global }
      expect(globals.map(&:rule_id)).to eq(["nonnegative"])
      expect(globals.map(&:instance)).to eq([nil])
    end
  end
end
