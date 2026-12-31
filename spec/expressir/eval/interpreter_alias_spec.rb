# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "expressir/eval"

# Issue #1048 residual 2: ALIAS statements (ISO 10303-11 13.2 alias
# statement; 10.3.1 alias visibility; 13.3 assignment). `ALIAS v FOR
# general_ref {qualifier};` implicitly declares v as a variable holding
# the value referenced by the qualified identifier; its scope extends
# to END_ALIAS and shadows outer bindings, which are restored when the
# scope ends. Entity instance values are references (attribute
# assignment through the alias reaches the instance, 13.3); simple and
# aggregate values are copied by assignment.
RSpec.describe Expressir::Eval::Interpreter do
  let(:schema) do
    Expressir::Express::Parser.from_exp(<<~EXPRESS).schemas.first
      SCHEMA alias_probe;
        TYPE posint = INTEGER;
        END_TYPE;

        ENTITY point;
          x, y, z : REAL;
        END_ENTITY;

        ENTITY line;
          start_point, end_point : point;
        END_ENTITY;

        ENTITY route;
          points : LIST OF point;
        END_ENTITY;

        ENTITY box;
          count : posint;
        END_ENTITY;

        FUNCTION calculate_length(the_line : line) : REAL;
          ALIAS s FOR the_line.start_point;
            ALIAS e FOR the_line.end_point;
              RETURN (SQRT((s.x - e.x)**2 + (s.y - e.y)**2 + (s.z - e.z)**2));
            END_ALIAS;
          END_ALIAS;
        END_FUNCTION;

        FUNCTION move_start(the_line : line) : REAL;
          ALIAS s FOR the_line.start_point;
            s.x := 10.0;
          END_ALIAS;
          RETURN (the_line.start_point.x);
        END_FUNCTION;

        FUNCTION alias_entity_type(h : line) : SET OF STRING;
          ALIAS s FOR h.start_point;
            RETURN (TYPEOF(s));
          END_ALIAS;
        END_FUNCTION;

        FUNCTION alias_posint_types(h : box) : SET OF STRING;
          ALIAS c FOR h.count;
            c := c + 1;
            RETURN (TYPEOF(c));
          END_ALIAS;
        END_FUNCTION;

        FUNCTION aggregate_read(route_1 : route) : REAL;
          ALIAS pts FOR route_1.points;
            ALIAS first FOR pts[1];
              RETURN (first.x + pts[2].x);
            END_ALIAS;
          END_ALIAS;
        END_FUNCTION;

        FUNCTION aggregate_mutation(route_1 : route) : REAL;
          ALIAS first FOR route_1.points[1];
            first.x := 4.0;
          END_ALIAS;
          RETURN (route_1.points[1].x);
        END_FUNCTION;

        FUNCTION swap_via_alias : INTEGER;
          LOCAL
            a : INTEGER := 1;
            b : INTEGER := 2;
          END_LOCAL;
          ALIAS first FOR a;
            first := b;
            b := 9;
          END_ALIAS;
          RETURN (a * 100 + b);
        END_FUNCTION;

        FUNCTION sequential_aliases : INTEGER;
          LOCAL
            a : INTEGER := 1;
            b : INTEGER := 2;
          END_LOCAL;
          ALIAS x FOR a;
            x := x + 10;
          END_ALIAS;
          ALIAS y FOR b;
            y := y + 20;
          END_ALIAS;
          RETURN (a * 100 + b);
        END_FUNCTION;

        FUNCTION nested_alias_restores(the_line : line) : REAL;
          ALIAS s FOR the_line.start_point;
            ALIAS s FOR the_line.end_point;
              s.x := 9.0;
            END_ALIAS;
            RETURN (s.x);
          END_ALIAS;
        END_FUNCTION;

        FUNCTION shadow_restores : INTEGER;
          LOCAL
            x : INTEGER := 0;
            other : INTEGER := 5;
          END_LOCAL;
          ALIAS x FOR other;
            x := 7;
          END_ALIAS;
          RETURN (x * 100 + other);
        END_FUNCTION;

        FUNCTION outer_modified : INTEGER;
          LOCAL
            n : INTEGER := 1;
            other : INTEGER := 5;
          END_LOCAL;
          ALIAS y FOR other;
            n := n + 4;
            y := y + 1;
          END_ALIAS;
          RETURN (n * 100 + other);
        END_FUNCTION;

        FUNCTION alias_out_of_scope : INTEGER;
          LOCAL
            a : INTEGER := 1;
          END_LOCAL;
          ALIAS tmp FOR a;
            tmp := 5;
          END_ALIAS;
          RETURN (tmp);
        END_FUNCTION;

        FUNCTION alias_escape_total : INTEGER;
          LOCAL
            a : INTEGER := 1;
            total : INTEGER := 0;
          END_LOCAL;
          REPEAT i := 1 TO 3;
            ALIAS tmp FOR a;
              total := total + i;
              IF i = 2 THEN
                ESCAPE;
              END_IF;
            END_ALIAS;
          END_REPEAT;
          RETURN (total);
        END_FUNCTION;

        FUNCTION alias_escape_cleanup : INTEGER;
          LOCAL
            a : INTEGER := 1;
            total : INTEGER := 0;
          END_LOCAL;
          REPEAT i := 1 TO 3;
            ALIAS tmp FOR a;
              total := total + i;
              IF i = 2 THEN
                ESCAPE;
              END_IF;
            END_ALIAS;
          END_REPEAT;
          RETURN (tmp);
        END_FUNCTION;

        FUNCTION alias_skip_total : INTEGER;
          LOCAL
            a : INTEGER := 1;
            total : INTEGER := 0;
          END_LOCAL;
          REPEAT i := 1 TO 3;
            ALIAS tmp FOR a;
              IF i = 2 THEN
                SKIP;
              END_IF;
              total := total + i;
            END_ALIAS;
          END_REPEAT;
          RETURN (total);
        END_FUNCTION;

        FUNCTION alias_skip_cleanup : INTEGER;
          LOCAL
            a : INTEGER := 1;
            total : INTEGER := 0;
          END_LOCAL;
          REPEAT i := 1 TO 3;
            ALIAS tmp FOR a;
              IF i = 2 THEN
                SKIP;
              END_IF;
              total := total + i;
            END_ALIAS;
          END_REPEAT;
          RETURN (tmp);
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
      FILE_SCHEMA(('ALIAS_PROBE'));
      ENDSEC;
      DATA;
      #1=POINT(0.0,0.0,0.0);
      #2=POINT(3.0,4.0,0.0);
      #10=LINE(#1,#2);
      #20=POINT(1.0,0.0,0.0);
      #21=POINT(2.0,0.0,0.0);
      #30=ROUTE((#20,#21));
      #40=BOX(5);
      ENDSEC;
      END-ISO-10303-21;
    P21
  end

  let(:interpreter) do
    described_class.new(schema: schema, population: population)
  end

  def instance(id)
    Expressir::Eval::Values::Instance.new(
      id: id, record: population.instances["##{id}"],
    )
  end

  it "reads nested entity attributes through nested aliases (13.2, 10.3.1)" do
    expect(interpreter.call("calculate_length", [instance("10")])).to eq(5.0)
  end

  it "assigns through an aliased entity instance to the original record (13.2, 13.3)" do
    expect(interpreter.call("move_start", [instance("10")])).to eq(10.0)
  end

  it "preserves the target's declared type identity through the alias (13.2, 15.25)" do
    expect(interpreter.call("alias_entity_type", [instance("10")]).elements)
      .to contain_exactly("POINT", "ALIAS_PROBE.POINT")
    expect(interpreter.call("alias_posint_types", [instance("40")]).elements)
      .to contain_exactly("ALIAS_PROBE.POSINT", "INTEGER", "NUMBER")
    expect(population.instances["#40"].params[0]).to eq(5)
  end

  it "aliases aggregate variables and their elements for read and assignment (13.2, 13.3)" do
    expect(interpreter.call("aggregate_read", [instance("30")])).to eq(3.0)
    expect(interpreter.call("aggregate_mutation", [instance("30")])).to eq(4.0)
  end

  it "holds a copy of a simple value; assigning the alias rebinds only the alias (13.2, 13.3)" do
    expect(interpreter.call("swap_via_alias", [])).to eq(109)
  end

  it "supports multiple sequential aliases in one scope (13.2)" do
    expect(interpreter.call("sequential_aliases", [])).to eq(102)
  end

  it "restores an outer alias binding after a nested alias with the same identifier (10.2, 10.3.1)" do
    expect(interpreter.call("nested_alias_restores", [instance("10")]))
      .to eq(0.0)
    expect(population.instances["#2"].params[0]).to eq(9.0)
  end

  it "restores a shadowed outer binding when the alias scope ends (10.2, 10.3.1)" do
    expect(interpreter.call("shadow_restores", [])).to eq(5)
  end

  it "keeps modifications of outer-scope variables made inside the alias scope (10.2)" do
    expect(interpreter.call("outer_modified", [])).to eq(505)
  end

  it "removes the alias identifier from scope after END_ALIAS (10.3.1)" do
    expect { interpreter.call("alias_out_of_scope", []) }
      .to raise_error(Expressir::Eval::Error, /unbound identifier 'tmp'/)
  end

  it "drops the alias scope on ESCAPE and SKIP (10.3.1, 13.6, 13.11)" do
    expect(interpreter.call("alias_escape_total", [])).to eq(3)
    expect { interpreter.call("alias_escape_cleanup", []) }
      .to raise_error(Expressir::Eval::Error, /unbound identifier 'tmp'/)
    expect(interpreter.call("alias_skip_total", [])).to eq(4)
    expect { interpreter.call("alias_skip_cleanup", []) }
      .to raise_error(Expressir::Eval::Error, /unbound identifier 'tmp'/)
  end
end
