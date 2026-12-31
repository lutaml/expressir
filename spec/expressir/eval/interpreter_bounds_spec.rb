# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "expressir/eval"

# Issue #1031 residual 1: declared aggregate bounds (ISO 10303-11
# 8.2.1-8.2.4) carried through the value model at binding boundaries
# (Part 21 attributes, locals, function results) and the bound
# functions of clause 15: HIBOUND 15.10, HIINDEX 15.11, LOBOUND 15.13,
# LOINDEX 15.17, SIZEOF 15.22. Aggregate indexing follows 12.6.1
# (ARRAY lower index, out-of-range indeterminate).
RSpec.describe Expressir::Eval::Interpreter do
  let(:schema) do
    Expressir::Express::Parser.from_exp(<<~EXPRESS).schemas.first
      SCHEMA bounds_probe;

        TYPE mylist = LIST [1:20] OF REAL;
        END_TYPE;

        TYPE matrix = ARRAY[-3:19] OF SET[2:4] OF LIST[0:?] OF INTEGER;
        END_TYPE;

        ENTITY holder;
          lst : mylist;
          mat : matrix;
          plain : LIST OF INTEGER;
          unbounded : LIST [2:?] OF INTEGER;
          se : SET [2:4] OF INTEGER;
          bg : BAG [0:5] OF INTEGER;
          ar : ARRAY[2:5] OF INTEGER;
        END_ENTITY;

        FUNCTION local_bounds : LIST OF INTEGER;
          LOCAL
            work : mylist := [1.0, 2.0];
            open_list : LIST OF INTEGER := [1, 2];
          END_LOCAL;
          work := [3.0];
          RETURN ([HIBOUND(work), LOBOUND(work),
                   HIBOUND(open_list), LOBOUND(open_list)]);
        END_FUNCTION;

        FUNCTION holder_bounds(h : holder) : LIST OF INTEGER;
          RETURN ([HIBOUND(h.lst), LOBOUND(h.lst),
                   HIBOUND(h.plain), LOBOUND(h.plain),
                   HIBOUND(h.unbounded), LOBOUND(h.unbounded),
                   HIINDEX(h.se), LOINDEX(h.se), SIZEOF(h.se),
                   HIBOUND(h.bg), LOBOUND(h.bg),
                   HIBOUND(h.ar), HIINDEX(h.ar), LOINDEX(h.ar), SIZEOF(h.ar)]);
        END_FUNCTION;

        FUNCTION nested_bounds(h : holder) : LIST OF INTEGER;
          RETURN ([HIBOUND(h.mat), LOBOUND(h.mat), SIZEOF(h.mat),
                   HIBOUND(h.mat[-3]), LOBOUND(h.mat[-3]),
                   HIBOUND(h.mat[-3][1]), LOBOUND(h.mat[-3][1]),
                   HIINDEX(h.mat[-3]), LOINDEX(h.mat[-3]),
                   HIINDEX(h.mat[-3][1]), LOINDEX(h.mat[-3][1]),
                   SIZEOF(h.mat[-3]), SIZEOF(h.mat[-3][1])]);
        END_FUNCTION;

        FUNCTION first_entry(h : holder) : INTEGER;
          RETURN (h.mat[-3][1][1]);
        END_FUNCTION;

        FUNCTION set_first_entry(h : holder) : INTEGER;
          LOCAL
            before : INTEGER := h.mat[-3][1][1];
          END_LOCAL;
          h.mat[-3][1][1] := 2;
          RETURN (before);
        END_FUNCTION;

        FUNCTION out_of_range(h : holder) : INTEGER;
          RETURN (h.mat[-4]);
        END_FUNCTION;

        FUNCTION make_list : mylist;
          RETURN ([1.0]);
        END_FUNCTION;

        FUNCTION return_bounds : LIST OF INTEGER;
          RETURN ([HIBOUND(make_list()), LOBOUND(make_list())]);
        END_FUNCTION;

      END_SCHEMA;
    EXPRESS
  end

  let(:population) do
    sets = Array.new(23) do |index|
      index.zero? ? "((1,9),(2))" : "((3),(4))"
    end
    Expressir::P21::Parser.parse(<<~P21)
      ISO-10303-21;
      HEADER;
      FILE_DESCRIPTION((''),'2;1');
      FILE_NAME('','','','','','','');
      FILE_SCHEMA(('BOUNDS_PROBE'));
      ENDSEC;
      DATA;
      #1=HOLDER((1.0,2.0),(#{sets.join(',')}),(1,2,3),(4,5),(1,2),(1,1,2),(10,20,30,40));
      ENDSEC;
      END-ISO-10303-21;
    P21
  end

  let(:interpreter) do
    described_class.new(schema: schema, population: population)
  end

  let(:holder) do
    Expressir::Eval::Values::Instance.new(
      id: "1", record: population.instances["#1"],
    )
  end

  def list(*elements)
    Expressir::Eval::Values::Aggregate.of(:list, elements)
  end

  it "carries local declared bounds and re-applies them on assignment (8.2.2, 15.10, 15.13)" do
    expect(interpreter.call("local_bounds", [])).to eq(
      list(20, 1, Expressir::Eval::Values::INDETERMINATE, 0),
    )
  end

  it "answers Part 21 attribute declared bounds (15.10-15.22, 8.2.1-8.2.4)" do
    expect(interpreter.call("holder_bounds", [holder])).to eq(
      list(20, 1,
           Expressir::Eval::Values::INDETERMINATE, 0,
           Expressir::Eval::Values::INDETERMINATE, 2,
           2, 1, 2,
           5, 0,
           5, 5, 2, 4),
    )
  end

  it "carries nested aggregate bounds through ARRAY/SET/LIST conversions (8.2.1)" do
    expect(interpreter.call("nested_bounds", [holder])).to eq(
      list(19, -3, 23,
           4, 2,
           Expressir::Eval::Values::INDETERMINATE, 0,
           2, 1,
           2, 1,
           2, 2),
    )
  end

  it "indexes ARRAY values from their declared lower index (12.6.1)" do
    expect(interpreter.call("first_entry", [holder])).to eq(1)
    expect(interpreter.call("set_first_entry", [holder])).to eq(1)
    expect(interpreter.call("first_entry", [holder])).to eq(2)
  end

  it "returns indeterminate for an ARRAY index outside LOINDEX..HIINDEX (12.6.1)" do
    expect(interpreter.call("out_of_range", [holder]))
      .to equal(Expressir::Eval::Values::INDETERMINATE)
  end

  it "applies the declared function result type to the returned value (15.25 NOTE)" do
    expect(interpreter.call("return_bounds", [])).to eq(list(20, 1))
  end

  it "keeps the ARRAY declared element count for SIZEOF (15.22, 8.2.1)" do
    array = Expressir::Eval::Values::Aggregate.of(
      :array, [9, 9],
      bounds: Expressir::Eval::Values::Bounds.new(low: 1, high: 4)
    )
    builtins = Expressir::Eval::Builtins.new(schema: schema)
    expect(builtins.call("SIZEOF", [array])).to eq(4)
    expect(builtins.call("HIINDEX", [array])).to eq(4)
    expect(builtins.call("LOINDEX", [array])).to eq(1)
    expect(builtins.call("HIBOUND", [array])).to eq(4)
    expect(builtins.call("LOBOUND", [array])).to eq(1)
  end

  it "returns indeterminate when declared bounds are unknown (15.10, 15.13)" do
    builtins = Expressir::Eval::Builtins.new(schema: schema)
    indeterminate = Expressir::Eval::Values::INDETERMINATE
    plain = Expressir::Eval::Values::Aggregate.of(:list, [1, 2])
    expect(builtins.call("HIBOUND", [plain])).to equal(indeterminate)
    expect(builtins.call("LOBOUND", [plain])).to eq(0)
    unknown_array = Expressir::Eval::Values::Aggregate.of(:array, [1])
    %w[HIBOUND HIINDEX LOBOUND LOINDEX SIZEOF].each do |name|
      expect(builtins.call(name, [unknown_array])).to equal(indeterminate)
    end
  end
end
