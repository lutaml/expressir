# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "expressir/eval"

# Issue #1048 residual 1: declared-type identity for simple values
# (ISO 10303-11 15.25 TYPEOF; simple data types 8.1.1-8.1.7; defined
# types 8.3.1; assignment compatibility 12.11; function result types
# 12.8; 15.25 NOTE on formal parameters). NUMBER-family members and
# strings carry a declared named type chain through local variables,
# function results, SELECT over simple types and Part 21 attributes,
# while arithmetic, comparison, equality and aggregate semantics stay
# the wrapped value's.
RSpec.describe Expressir::Eval::Interpreter do
  describe "defined types over simple data types (15.25, 8.3.1)" do
    let(:exp_file) do
      Expressir::Express::Parser.from_exp(<<~EXPRESS)
        SCHEMA simple_identity;
          TYPE posint = INTEGER;
          END_TYPE;

          TYPE deep_posint = posint;
          END_TYPE;

          TYPE label = STRING;
          END_TYPE;

          TYPE bitstr = BINARY;
          END_TYPE;

          TYPE flag = LOGICAL;
          END_TYPE;

          TYPE measure = REAL;
          END_TYPE;

          TYPE anynum = NUMBER;
          END_TYPE;

          TYPE choice = SELECT (posint, label);
          END_TYPE;

          TYPE real_choice = SELECT (measure);
          END_TYPE;

          FUNCTION local_posint_types : SET OF STRING;
            LOCAL
              n : posint := 5;
            END_LOCAL;
            RETURN (TYPEOF(n));
          END_FUNCTION;

          FUNCTION deep_chain_types : SET OF STRING;
            LOCAL
              n : deep_posint := 5;
            END_LOCAL;
            RETURN (TYPEOF(n));
          END_FUNCTION;

          FUNCTION label_types : SET OF STRING;
            LOCAL
              s : label := 'x';
            END_LOCAL;
            RETURN (TYPEOF(s));
          END_FUNCTION;

          FUNCTION binary_types : SET OF STRING;
            LOCAL
              b : bitstr := %0101;
            END_LOCAL;
            RETURN (TYPEOF(b));
          END_FUNCTION;

          FUNCTION flag_types : SET OF STRING;
            LOCAL
              f : flag := TRUE;
            END_LOCAL;
            RETURN (TYPEOF(f));
          END_FUNCTION;

          FUNCTION flag_unknown_types : SET OF STRING;
            LOCAL
              f : flag := UNKNOWN;
            END_LOCAL;
            RETURN (TYPEOF(f));
          END_FUNCTION;

          FUNCTION number_types : SET OF STRING;
            LOCAL
              x : anynum := 3;
            END_LOCAL;
            RETURN (TYPEOF(x));
          END_FUNCTION;

          FUNCTION measure_integer_types : SET OF STRING;
            LOCAL
              m : measure := 2;
            END_LOCAL;
            RETURN (TYPEOF(m));
          END_FUNCTION;

          FUNCTION measure_real_types : SET OF STRING;
            LOCAL
              m : measure := 2.5;
            END_LOCAL;
            RETURN (TYPEOF(m));
          END_FUNCTION;

          FUNCTION select_integer_types : SET OF STRING;
            LOCAL
              c : choice := 5;
            END_LOCAL;
            RETURN (TYPEOF(c));
          END_FUNCTION;

          FUNCTION select_string_types : SET OF STRING;
            LOCAL
              c : choice := 'a';
            END_LOCAL;
            RETURN (TYPEOF(c));
          END_FUNCTION;

          FUNCTION select_real_types : SET OF STRING;
            LOCAL
              c : real_choice := 2.5;
            END_LOCAL;
            RETURN (TYPEOF(c));
          END_FUNCTION;

          FUNCTION arithmetic_semantics : LIST OF INTEGER;
            LOCAL
              n : posint := 4;
              m : measure := 2;
              s : label := 'ab';
              ok : LIST OF INTEGER := [];
            END_LOCAL;
            IF (n + m = 6) AND (n * 2 = 8) AND (n - 1 = 3) AND (n > 3)
              AND (n = 4) AND (n IN [4, 5]) AND (s + 'c' = 'abc')
              AND (s LIKE 'a*') AND (LENGTH(s) = 2) AND ODD(n + 1) THEN
              ok := [n, m];
            END_IF;
            RETURN (ok);
          END_FUNCTION;

          FUNCTION partial_arithmetic_types : SET OF STRING;
            LOCAL
              n : posint := 4;
            END_LOCAL;
            RETURN (TYPEOF(n + 1));
          END_FUNCTION;

          FUNCTION assign_reapplies_types : SET OF STRING;
            LOCAL
              n : posint := 5;
            END_LOCAL;
            n := n + 1;
            RETURN (TYPEOF(n));
          END_FUNCTION;

          FUNCTION assign_value : INTEGER;
            LOCAL
              n : posint := 5;
            END_LOCAL;
            n := n + 1;
            RETURN (n);
          END_FUNCTION;

          FUNCTION return_posint : posint;
            RETURN (7);
          END_FUNCTION;

          FUNCTION return_result_types : SET OF STRING;
            RETURN (TYPEOF(return_posint()));
          END_FUNCTION;

          FUNCTION formal_note_types(x : NUMBER) : SET OF STRING;
            RETURN (TYPEOF(x));
          END_FUNCTION;

          FUNCTION formal_note_caller : SET OF STRING;
            LOCAL
              n : posint := 3;
            END_LOCAL;
            RETURN (formal_note_types(n));
          END_FUNCTION;
        END_SCHEMA;

        SCHEMA another_simple;
          REFERENCE FROM simple_identity (posint AS hisposint);

          FUNCTION imported_posint_types : SET OF STRING;
            LOCAL
              n : hisposint := 5;
            END_LOCAL;
            RETURN (TYPEOF(n));
          END_FUNCTION;
        END_SCHEMA;
      EXPRESS
    end

    let(:schema) { exp_file.schemas[0] }
    let(:another_schema) { exp_file.schemas[1] }
    let(:interpreter) { described_class.new(schema: schema) }

    def types_for(function_name, interp = interpreter)
      interp.call(function_name, []).elements
    end

    it "names a defined type over INTEGER with the simple type and its generalization (15.25)" do
      expect(types_for("local_posint_types"))
        .to contain_exactly("SIMPLE_IDENTITY.POSINT", "INTEGER", "NUMBER")
    end

    it "follows a defined-type chain through named simple types (15.25 step 2)" do
      expect(types_for("deep_chain_types")).to contain_exactly(
        "SIMPLE_IDENTITY.DEEP_POSINT", "SIMPLE_IDENTITY.POSINT",
        "INTEGER", "NUMBER"
      )
    end

    it "names a defined type over STRING (8.1.6, 15.25)" do
      expect(types_for("label_types"))
        .to contain_exactly("SIMPLE_IDENTITY.LABEL", "STRING")
    end

    it "names a defined type over BINARY (8.1.7, 15.25)" do
      expect(types_for("binary_types"))
        .to contain_exactly("SIMPLE_IDENTITY.BITSTR", "BINARY")
    end

    it "names a defined type over LOGICAL and keeps the logical value rules (8.1.4, 15.25)" do
      expect(types_for("flag_types"))
        .to contain_exactly("SIMPLE_IDENTITY.FLAG", "BOOLEAN", "LOGICAL")
      expect(types_for("flag_unknown_types"))
        .to contain_exactly("SIMPLE_IDENTITY.FLAG", "LOGICAL")
    end

    it "names defined types over NUMBER and REAL and widens INTEGER to REAL (8.1.1, 8.1.2, 12.11)" do
      expect(types_for("number_types"))
        .to contain_exactly("SIMPLE_IDENTITY.ANYNUM", "NUMBER", "INTEGER")
      expect(types_for("measure_integer_types")).to contain_exactly(
        "SIMPLE_IDENTITY.MEASURE", "REAL", "INTEGER", "NUMBER"
      )
      expect(types_for("measure_real_types")).to contain_exactly(
        "SIMPLE_IDENTITY.MEASURE", "REAL", "NUMBER"
      )
    end

    it "expands SELECT members instantiated by the simple value (15.25)" do
      expect(types_for("select_integer_types")).to contain_exactly(
        "SIMPLE_IDENTITY.CHOICE", "SIMPLE_IDENTITY.POSINT",
        "INTEGER", "NUMBER"
      )
      expect(types_for("select_string_types")).to contain_exactly(
        "SIMPLE_IDENTITY.CHOICE", "SIMPLE_IDENTITY.LABEL", "STRING"
      )
      expect(types_for("select_real_types")).to contain_exactly(
        "SIMPLE_IDENTITY.REAL_CHOICE", "SIMPLE_IDENTITY.MEASURE",
        "REAL", "NUMBER"
      )
    end

    it "keeps arithmetic, comparison, equality and aggregate semantics unchanged (12.1, 12.2, 12.5, 12.6)" do
      result = interpreter.call("arithmetic_semantics", [])
      expect(result.elements).to eq([4, 2])
    end

    it "does not carry a named type through expression results (12.1, 12.8)" do
      expect(types_for("partial_arithmetic_types"))
        .to contain_exactly("INTEGER", "NUMBER")
    end

    it "re-applies the declared type on assignment (13.3)" do
      expect(types_for("assign_reapplies_types"))
        .to contain_exactly("SIMPLE_IDENTITY.POSINT", "INTEGER", "NUMBER")
      expect(interpreter.call("assign_value", [])).to eq(6)
    end

    it "applies the declared function result type (12.8, 15.25 NOTE)" do
      expect(types_for("return_result_types"))
        .to contain_exactly("SIMPLE_IDENTITY.POSINT", "INTEGER", "NUMBER")
      expect(interpreter.call("return_posint", [])).to eq(7)
    end

    it "keeps the actual argument's declaration for a formal parameter (15.25 NOTE)" do
      expect(types_for("formal_note_caller"))
        .to contain_exactly("SIMPLE_IDENTITY.POSINT", "INTEGER", "NUMBER")
      expect(interpreter.call("formal_note_types", [5]).elements)
        .to contain_exactly("INTEGER", "NUMBER")
    end

    it "reads the declared identity from the returned simple value directly (15.25)" do
      value = interpreter.call("return_posint", [])
      expect(interpreter.call("TYPEOF", [value]).elements)
        .to contain_exactly("SIMPLE_IDENTITY.POSINT", "INTEGER", "NUMBER")
    end

    it "reports interface-renamed and origin schema names (11.2, 15.25)" do
      other = described_class.new(schema: another_schema)
      expect(types_for("imported_posint_types", other)).to contain_exactly(
        "ANOTHER_SIMPLE.HISPOSINT", "SIMPLE_IDENTITY.POSINT",
        "INTEGER", "NUMBER"
      )
    end
  end

  describe "Part 21 attributes and mutations (15.25, 13.3)" do
    let(:exp_file) do
      Expressir::Express::Parser.from_exp(<<~EXPRESS)
        SCHEMA simple_attr;
          TYPE posint = INTEGER;
          END_TYPE;

          TYPE label = STRING;
          END_TYPE;

          TYPE bitstr = BINARY;
          END_TYPE;

          TYPE flag = LOGICAL;
          END_TYPE;

          TYPE choice = SELECT (posint, label);
          END_TYPE;

          ENTITY item;
            count : posint;
            name : label;
            raw : INTEGER;
            ratio : REAL;
            bits : bitstr;
            ok : flag;
            items : LIST OF posint;
            pick : choice;
          END_ENTITY;

          FUNCTION attr_count_types(h : item) : SET OF STRING;
            RETURN (TYPEOF(h.count));
          END_FUNCTION;

          FUNCTION attr_name_types(h : item) : SET OF STRING;
            RETURN (TYPEOF(h.name));
          END_FUNCTION;

          FUNCTION attr_raw_types(h : item) : SET OF STRING;
            RETURN (TYPEOF(h.raw));
          END_FUNCTION;

          FUNCTION attr_ratio_types(h : item) : SET OF STRING;
            RETURN (TYPEOF(h.ratio));
          END_FUNCTION;

          FUNCTION attr_bits_types(h : item) : SET OF STRING;
            RETURN (TYPEOF(h.bits));
          END_FUNCTION;

          FUNCTION attr_ok_types(h : item) : SET OF STRING;
            RETURN (TYPEOF(h.ok));
          END_FUNCTION;

          FUNCTION attr_items_types(h : item) : SET OF STRING;
            RETURN (TYPEOF(h.items));
          END_FUNCTION;

          FUNCTION attr_item_element_types(h : item) : SET OF STRING;
            RETURN (TYPEOF(h.items[1]));
          END_FUNCTION;

          FUNCTION attr_pick_types(h : item) : SET OF STRING;
            RETURN (TYPEOF(h.pick));
          END_FUNCTION;

          FUNCTION write_count(h : item) : SET OF STRING;
            h.count := 9;
            RETURN (TYPEOF(h.count));
          END_FUNCTION;

          FUNCTION write_item_element(h : item) : SET OF STRING;
            h.items[1] := 11;
            RETURN (TYPEOF(h.items[1]));
          END_FUNCTION;

          FUNCTION ratio_equality(h : item) : LIST OF INTEGER;
            LOCAL
              ok : LIST OF INTEGER := [];
            END_LOCAL;
            IF (h.ratio = 2.0) AND (h.ratio + 1.0 = 3.0) AND (h.count = 5) THEN
              ok := [1];
            END_IF;
            RETURN (ok);
          END_FUNCTION;
        END_SCHEMA;
      EXPRESS
    end

    let(:schema) { exp_file.schemas.first }
    let(:population) do
      Expressir::P21::Parser.parse(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_DESCRIPTION((''),'2;1');
        FILE_NAME('','','','','','','');
        FILE_SCHEMA(('SIMPLE_ATTR'));
        ENDSEC;
        DATA;
        #1=ITEM(5,'abc',5,2,"52",.T.,(7,8),5);
        ENDSEC;
        END-ISO-10303-21;
      P21
    end
    let(:interpreter) do
      described_class.new(schema: schema, population: population)
    end
    let(:item) do
      Expressir::Eval::Values::Instance.new(
        id: "1", record: population.instances["#1"],
      )
    end

    def types_for(function_name)
      interpreter.call(function_name, [item]).elements
    end

    it "carries the declared named simple type from Part 21 attributes (15.25 kind 5)" do
      expect(types_for("attr_count_types"))
        .to contain_exactly("SIMPLE_ATTR.POSINT", "INTEGER", "NUMBER")
      expect(types_for("attr_name_types"))
        .to contain_exactly("SIMPLE_ATTR.LABEL", "STRING")
      expect(types_for("attr_bits_types"))
        .to contain_exactly("SIMPLE_ATTR.BITSTR", "BINARY")
      expect(types_for("attr_ok_types"))
        .to contain_exactly("SIMPLE_ATTR.FLAG", "BOOLEAN", "LOGICAL")
      expect(types_for("attr_pick_types")).to contain_exactly(
        "SIMPLE_ATTR.CHOICE", "SIMPLE_ATTR.POSINT", "INTEGER", "NUMBER"
      )
    end

    it "keeps plain simple attributes untyped and widens REAL to its declared kind" do
      expect(types_for("attr_raw_types")).to contain_exactly("INTEGER", "NUMBER")
      expect(types_for("attr_ratio_types"))
        .to contain_exactly("REAL", "INTEGER", "NUMBER")
    end

    it "applies aggregate element declared types from Part 21 arrays (15.25)" do
      expect(types_for("attr_items_types")).to contain_exactly("LIST")
      expect(types_for("attr_item_element_types"))
        .to contain_exactly("SIMPLE_ATTR.POSINT", "INTEGER", "NUMBER")
    end

    it "writes plain Part 21 data and re-applies the declaration on read (13.3, 15.25)" do
      expect(types_for("write_count"))
        .to contain_exactly("SIMPLE_ATTR.POSINT", "INTEGER", "NUMBER")
      expect(population.instances["#1"].params[0]).to eq(9)
      expect(population.instances["#1"].params[0]).not_to be_a(Expressir::Eval::Values::Simple)

      expect(types_for("write_item_element"))
        .to contain_exactly("SIMPLE_ATTR.POSINT", "INTEGER", "NUMBER")
      expect(population.instances["#1"].params[6]).to eq([11, 8])
      expect(population.instances["#1"].params[6].first)
        .not_to be_a(Expressir::Eval::Values::Simple)
    end

    it "compares and computes with Part 21 simple values transparently (12.1, 12.2)" do
      expect(interpreter.call("ratio_equality", [item]).elements).to eq([1])
    end
  end
end
