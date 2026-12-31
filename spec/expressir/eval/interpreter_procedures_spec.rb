# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "expressir/eval"

# Issue #1031 residual 4: user-defined procedure calls (ISO 10303-11
# 13.8 procedure call statement, 9.5.2 procedure declarations, 9.5.3
# parameters: VAR changes propagate to the point of invocation, non-VAR
# changes do not; 13.10 RETURN). Entity instance mutation through an
# argument is visible to the caller (9.5.1 NOTE: instances are assigned
# by reference).
RSpec.describe Expressir::Eval::Interpreter do
  let(:schema) do
    Expressir::Express::Parser.from_exp(<<~EXPRESS).schemas.first
      SCHEMA proc_probe;
        ENTITY node;
          label : STRING;
        END_ENTITY;

        PROCEDURE swap(VAR a, b : INTEGER);
          LOCAL
            t : INTEGER;
          END_LOCAL;
          t := a;
          a := b;
          b := t;
        END_PROCEDURE;

        FUNCTION swap_probe(x, y : INTEGER) : LIST OF INTEGER;
          LOCAL
            a : INTEGER := x;
            b : INTEGER := y;
          END_LOCAL;
          swap(a, b);
          RETURN ([a, b]);
        END_FUNCTION;

        PROCEDURE bump(VAR n : INTEGER);
          n := n + 1;
        END_PROCEDURE;

        FUNCTION bump_probe : LIST OF INTEGER;
          LOCAL
            xs : LIST OF INTEGER := [1, 2, 3];
          END_LOCAL;
          bump(xs[2]);
          RETURN (xs);
        END_FUNCTION;

        PROCEDURE mutate_copy(n : INTEGER);
          n := 99;
        END_PROCEDURE;

        FUNCTION copy_probe : INTEGER;
          LOCAL
            v : INTEGER := 7;
          END_LOCAL;
          mutate_copy(v);
          RETURN (v);
        END_FUNCTION;

        PROCEDURE append_twice(VAR xs : LIST OF INTEGER; e : INTEGER);
          INSERT(xs, e, SIZEOF(xs));
          INSERT(xs, e, SIZEOF(xs));
        END_PROCEDURE;

        FUNCTION append_probe : LIST OF INTEGER;
          LOCAL
            work : LIST OF INTEGER := [1];
          END_LOCAL;
          append_twice(work, 7);
          RETURN (work);
        END_FUNCTION;

        PROCEDURE early_return(VAR n : INTEGER);
          n := 1;
          RETURN;
          n := 2;
        END_PROCEDURE;

        FUNCTION early_probe : INTEGER;
          LOCAL
            v : INTEGER := 0;
          END_LOCAL;
          early_return(v);
          RETURN (v);
        END_FUNCTION;

        FUNCTION nested_probe(x : INTEGER) : INTEGER;
          PROCEDURE bump_outer;
            v := v + 1;
          END_PROCEDURE;
          LOCAL
            v : INTEGER := x;
          END_LOCAL;
          bump_outer;
          RETURN (v);
        END_FUNCTION;

        PROCEDURE set_label(n : node; text : STRING);
          n.label := text;
        END_PROCEDURE;

        FUNCTION set_label_probe(n : node) : STRING;
          set_label(n, 'changed');
          RETURN (n.label);
        END_FUNCTION;

        PROCEDURE set_label_var(VAR n : node);
          n.label := 'var-changed';
        END_PROCEDURE;

        FUNCTION set_label_var_probe(n : node) : STRING;
          LOCAL
            p : node := n;
          END_LOCAL;
          set_label_var(p);
          RETURN (p.label);
        END_FUNCTION;

        PROCEDURE replace(VAR n : node; other : node);
          n := other;
        END_PROCEDURE;

        FUNCTION replace_probe(a : node; b : node) : STRING;
          LOCAL
            x : node := a;
          END_LOCAL;
          replace(x, b);
          RETURN (x.label);
        END_FUNCTION;

        FUNCTION bad_arity : INTEGER;
          LOCAL
            a : INTEGER := 1;
          END_LOCAL;
          swap(a);
          RETURN (a);
        END_FUNCTION;

        FUNCTION bad_var : INTEGER;
          LOCAL
            x : INTEGER := 1;
          END_LOCAL;
          bump(x + 1);
          RETURN (x);
        END_FUNCTION;

        PROCEDURE bad_return_proc;
          RETURN (1);
        END_PROCEDURE;

        FUNCTION bad_return : INTEGER;
          bad_return_proc;
          RETURN (0);
        END_FUNCTION;

        FUNCTION unknown_proc : INTEGER;
          no_such_proc;
          RETURN (0);
        END_FUNCTION;
      END_SCHEMA;
    EXPRESS
  end

  let(:population) do
    Expressir::P21::Parser.parse(<<~P21)
      ISO-10303-21;
      HEADER;
      FILE_DESCRIPTION((''),'2;1');
      FILE_NAME('','','','','','','');
      FILE_SCHEMA(('PROC_PROBE'));
      ENDSEC;
      DATA;
      #1=NODE('orig');
      #2=NODE('other');
      ENDSEC;
      END-ISO-10303-21;
    P21
  end

  let(:interpreter) do
    described_class.new(schema: schema, population: population)
  end

  def list(*elements)
    Expressir::Eval::Values::Aggregate.of(:list, elements)
  end

  def instance(id)
    Expressir::Eval::Values::Instance.new(
      id: id, record: population.instances["##{id}"],
    )
  end

  it "swaps VAR parameters through locals and writes back to the caller (9.5.2, 9.5.3)" do
    expect(interpreter.call("swap_probe", [1, 2])).to eq(list(2, 1))
  end

  it "propagates changes to a VAR aggregate element (9.5.3)" do
    expect(interpreter.call("bump_probe", [])).to eq(list(1, 3, 3))
  end

  it "does not propagate changes to a non-VAR parameter (9.5.3)" do
    expect(interpreter.call("copy_probe", [])).to eq(7)
  end

  it "passes a VAR list through built-in INSERT calls and updates the caller (16.1, 13.8)" do
    expect(interpreter.call("append_probe", [])).to eq(list(1, 7, 7))
  end

  it "stops at a RETURN statement without an expression (13.10)" do
    expect(interpreter.call("early_probe", [])).to eq(1)
  end

  it "lets a nested procedure modify an outer-scope local (9.5.2)" do
    expect(interpreter.call("nested_probe", [4])).to eq(5)
  end

  it "mutates an entity argument instance by reference (9.5.1 NOTE, 13.3)" do
    node = instance("1")
    expect(interpreter.call("set_label_probe", [node])).to eq("changed")
    expect(population.instances["#1"].params[0]).to eq("changed")
  end

  it "mutates an entity instance passed as a VAR parameter (9.5.2, 13.3)" do
    node = instance("1")
    expect(interpreter.call("set_label_var_probe", [node])).to eq("var-changed")
    expect(population.instances["#1"].params[0]).to eq("var-changed")
  end

  it "rebinds a VAR entity variable at the point of invocation (9.5.3)" do
    expect(interpreter.call("replace_probe", [instance("1"), instance("2")]))
      .to eq("other")
  end

  it "rejects an actual parameter count mismatch (13.8)" do
    expect { interpreter.call("bad_arity", []) }
      .to raise_error(Expressir::Eval::Error,
                      /expects 2 argument\(s\), got 1 \(13\.8\)/)
  end

  it "requires a variable actual for a VAR formal parameter (9.5.3, 13.8)" do
    expect { interpreter.call("bad_var", []) }
      .to raise_error(Expressir::Eval::Error,
                      /VAR parameter 'n' requires a variable actual \(13\.8\)/)
  end

  it "rejects an expression on RETURN inside a procedure (13.10)" do
    expect { interpreter.call("bad_return", []) }
      .to raise_error(Expressir::Eval::Error,
                      /shall not specify an expression \(13\.10\)/)
  end

  it "reports an unknown procedure name (13.8)" do
    expect { interpreter.call("unknown_proc", []) }
      .to raise_error(Expressir::Eval::Error, /unknown procedure 'NO_SUCH_PROC'/)
  end
end
