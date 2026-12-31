# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "expressir/eval"

# Issue #1031 residuals 2 and 3: TYPEOF defined-type chains,
# extensible-enumeration extensions and USE/REFERENCE interface names
# (ISO 10303-11 15.25, clause 11); ROLESOF / USEDIN interface-chained
# role names (15.20 example, 15.26).
RSpec.describe Expressir::Eval::Interpreter do
  describe "TYPEOF (15.25)" do
    let(:exp_file) do
      Expressir::Express::Parser.from_exp(<<~EXPRESS)
        SCHEMA this_schema;
          TYPE mylist = LIST [1:20] OF REAL;
          END_TYPE;

          TYPE mydeep = mylist;
          END_TYPE;

          FUNCTION local_types : SET OF STRING;
            LOCAL
              lst : mylist := [1.0];
            END_LOCAL;
            RETURN (TYPEOF(lst));
          END_FUNCTION;

          FUNCTION deep_types : SET OF STRING;
            LOCAL
              lst : mydeep := [1.0];
            END_LOCAL;
            RETURN (TYPEOF(lst));
          END_FUNCTION;
        END_SCHEMA;

        SCHEMA another_schema;
          REFERENCE FROM this_schema (mylist AS hislist);

          FUNCTION imported_types : SET OF STRING;
            LOCAL
              lst : hislist := [1.0];
            END_LOCAL;
            RETURN (TYPEOF(lst));
          END_FUNCTION;

          FUNCTION imported_bounds : LIST OF INTEGER;
            LOCAL
              lst : hislist := [1.0];
            END_LOCAL;
            RETURN ([HIBOUND(lst), LOBOUND(lst)]);
          END_FUNCTION;
        END_SCHEMA;
      EXPRESS
    end

    let(:this_schema) { exp_file.schemas[0] }
    let(:another_schema) { exp_file.schemas[1] }

    def types_for(schema, function_name)
      described_class.new(schema: schema)
        .call(function_name, []).elements
    end

    it "reports a named aggregate type and the aggregation type (15.25 example)" do
      expect(types_for(this_schema, "local_types"))
        .to contain_exactly("THIS_SCHEMA.MYLIST", "LIST")
    end

    it "traverses a defined-type chain (15.25 step 2)" do
      expect(types_for(this_schema, "deep_types"))
        .to contain_exactly("THIS_SCHEMA.MYDEEP", "THIS_SCHEMA.MYLIST", "LIST")
    end

    it "reports the interface-renamed alias and origin schema names (15.25 example)" do
      expect(types_for(another_schema, "imported_types"))
        .to contain_exactly("ANOTHER_SCHEMA.HISLIST", "THIS_SCHEMA.MYLIST",
                            "LIST")
    end

    it "carries declared bounds through a REFERENCE-renamed aggregate type (8.2.2)" do
      expect(described_class.new(schema: another_schema)
        .call("imported_bounds", [])).to eq(
          Expressir::Eval::Values::Aggregate.of(:list, [20, 1]),
        )
    end

    it "traverses chained USE interfaces with renames (11.3, 15.25)" do
      chained = Expressir::Express::Parser.from_exp(<<~EXPRESS)
        SCHEMA s1;
          TYPE mylist = LIST [1:20] OF REAL;
          END_TYPE;
        END_SCHEMA;

        SCHEMA s2;
          USE FROM s1 (mylist AS hislist);
        END_SCHEMA;

        SCHEMA s3;
          USE FROM s2 (hislist AS theirs);

          FUNCTION chained_types : SET OF STRING;
            LOCAL
              lst : theirs := [1.0];
            END_LOCAL;
            RETURN (TYPEOF(lst));
          END_FUNCTION;
        END_SCHEMA;
      EXPRESS
      expect(types_for(chained.schemas[2], "chained_types"))
        .to contain_exactly("S3.THEIRS", "S2.HISLIST", "S1.MYLIST", "LIST")
    end
  end

  describe "TYPEOF extensible enumerations (8.4.1, 15.25)" do
    let(:schema) do
      Expressir::Express::Parser.from_exp(<<~EXPRESS).schemas.first
        SCHEMA enum_probe;
          TYPE colour = EXTENSIBLE ENUMERATION OF (red);
          END_TYPE;

          TYPE stop_light = ENUMERATION BASED_ON colour WITH (yellow, green);
          END_TYPE;

          TYPE canadian_flag = EXTENSIBLE ENUMERATION BASED_ON colour WITH (white);
          END_TYPE;

          TYPE more_flag = EXTENSIBLE ENUMERATION BASED_ON canadian_flag
            WITH (blue);
          END_TYPE;

          TYPE leaf_flag = ENUMERATION BASED_ON more_flag WITH (violet);
          END_TYPE;

          ENTITY signal;
            c : colour;
            s : stop_light;
            f : canadian_flag;
          END_ENTITY;

          FUNCTION literal_types : SET OF STRING;
            RETURN (TYPEOF(colour.red));
          END_FUNCTION;

          FUNCTION colour_types(h : signal) : SET OF STRING;
            RETURN (TYPEOF(h.c));
          END_FUNCTION;

          FUNCTION stop_types(h : signal) : SET OF STRING;
            RETURN (TYPEOF(h.s));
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
        FILE_SCHEMA(('ENUM_PROBE'));
        ENDSEC;
        DATA;
        #1=SIGNAL(.red.,.yellow.,.white.);
        ENDSEC;
        END-ISO-10303-21;
      P21
    end

    let(:interpreter) do
      described_class.new(schema: schema, population: population)
    end

    let(:signal) do
      Expressir::Eval::Values::Instance.new(
        id: "1", record: population.instances["#1"],
      )
    end

    def family(name)
      ["ENUM_PROBE.#{name.upcase}", name.upcase]
    end

    it "adds all extension enumeration types for an extensible enumeration (15.25)" do
      expected = family("colour") + family("stop_light") +
        family("canadian_flag") + family("more_flag") + family("leaf_flag")
      expect(interpreter.call("literal_types", []).elements)
        .to match_array(expected)
    end

    it "types a Part 21 enumeration attribute and follows its extensions (15.25, 8.4.1)" do
      expected = family("colour") + family("stop_light") +
        family("canadian_flag") + family("more_flag") + family("leaf_flag")
      expect(interpreter.call("colour_types", [signal]).elements)
        .to match_array(expected)
    end

    it "walks the BASED_ON chain upward for an extending enumeration (15.25)" do
      expect(interpreter.call("stop_types", [signal]).elements)
        .to match_array(family("stop_light") + family("colour"))
    end
  end

  describe "TYPEOF entity interface names (15.25, clause 11)" do
    let(:exp_file) do
      Expressir::Express::Parser.from_exp(<<~EXPRESS)
        SCHEMA that_schema;
          ENTITY point;
            x, y, z : REAL;
          END_ENTITY;

          ENTITY line;
            start, end : point;
          END_ENTITY;
        END_SCHEMA;

        SCHEMA this_schema;
          USE FROM that_schema (point, line);

          TYPE point_alias = point;
          END_TYPE;

          ENTITY circle;
            centre : point;
            radius : REAL;
          END_ENTITY;

          ENTITY holder;
            p : point_alias;
          END_ENTITY;

          FUNCTION point_types(p : point) : SET OF STRING;
            RETURN (TYPEOF(p));
          END_FUNCTION;

          FUNCTION holder_types(h : holder) : SET OF STRING;
            RETURN (TYPEOF(h.p));
          END_FUNCTION;

          FUNCTION line_start_types(l : line) : SET OF STRING;
            RETURN (TYPEOF(l.start));
          END_FUNCTION;
        END_SCHEMA;
      EXPRESS
    end

    let(:this_schema) { exp_file.schemas[1] }
    let(:population) do
      Expressir::P21::Parser.parse(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_DESCRIPTION((''),'2;1');
        FILE_NAME('','','','','','','');
        FILE_SCHEMA(('THIS_SCHEMA'));
        ENDSEC;
        DATA;
        #1=POINT(0.0,0.0,0.0);
        #2=POINT(1.0,0.0,0.0);
        #10=CIRCLE(#1,1.0);
        #15=HOLDER(#1);
        #20=LINE(#1,#2);
        ENDSEC;
        END-ISO-10303-21;
      P21
    end
    let(:interpreter) do
      described_class.new(schema: this_schema, population: population)
    end

    def instance(id)
      Expressir::Eval::Values::Instance.new(
        id: id, record: population.instances["##{id}"],
      )
    end

    it "reports the USE'd entity under both schema names (15.25 step 5)" do
      expect(interpreter.call("point_types", [instance("1")]).elements)
        .to contain_exactly("POINT", "THIS_SCHEMA.POINT", "THAT_SCHEMA.POINT")
    end

    it "reports a defined-type alias and the entity it references (15.25)" do
      expect(interpreter.call("holder_types", [instance("15")]).elements)
        .to contain_exactly("POINT_ALIAS", "THIS_SCHEMA.POINT_ALIAS",
                            "POINT", "THIS_SCHEMA.POINT", "THAT_SCHEMA.POINT")
    end

    it "resolves an imported entity's attribute declared in its origin schema" do
      expect(interpreter.call("line_start_types", [instance("20")]).elements)
        .to contain_exactly("POINT", "THIS_SCHEMA.POINT", "THAT_SCHEMA.POINT")
    end
  end

  describe "ROLESOF / USEDIN interface-chained role names (15.20, 15.26)" do
    let(:exp_file) do
      Expressir::Express::Parser.from_exp(<<~EXPRESS)
        SCHEMA that_schema;
          ENTITY point;
            x, y, z : REAL;
          END_ENTITY;

          ENTITY line;
            start, end : point;
          END_ENTITY;
        END_SCHEMA;

        SCHEMA this_schema;
          USE FROM that_schema (point, line);

          ENTITY circle;
            centre : point;
            radius : REAL;
          END_ENTITY;

          FUNCTION roles_of(p : point) : SET OF STRING;
            RETURN (ROLESOF(p));
          END_FUNCTION;

          FUNCTION used_in(p : point; r : STRING) : BAG OF GENERIC;
            RETURN (USEDIN(p, r));
          END_FUNCTION;
        END_SCHEMA;

        SCHEMA mid_schema;
          USE FROM this_schema (line);
        END_SCHEMA;

        SCHEMA top_schema;
          USE FROM mid_schema (line AS seg);
          USE FROM this_schema (point);

          ENTITY path;
            first : seg;
          END_ENTITY;

          FUNCTION top_roles(p : point) : SET OF STRING;
            RETURN (ROLESOF(p));
          END_FUNCTION;

          FUNCTION top_used(p : point; r : STRING) : BAG OF GENERIC;
            RETURN (USEDIN(p, r));
          END_FUNCTION;
        END_SCHEMA;
      EXPRESS
    end

    let(:this_schema) { exp_file.schemas[1] }
    let(:top_schema) { exp_file.schemas[3] }

    let(:this_population) do
      Expressir::P21::Parser.parse(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_DESCRIPTION((''),'2;1');
        FILE_NAME('','','','','','','');
        FILE_SCHEMA(('THIS_SCHEMA'));
        ENDSEC;
        DATA;
        #1=POINT(0.0,0.0,0.0);
        #2=POINT(1.0,0.0,0.0);
        #10=CIRCLE(#1,1.0);
        #20=LINE(#1,#2);
        ENDSEC;
        END-ISO-10303-21;
      P21
    end

    let(:this_interpreter) do
      described_class.new(schema: this_schema, population: this_population)
    end

    let(:top_population) do
      Expressir::P21::Parser.parse(<<~P21)
        ISO-10303-21;
        HEADER;
        FILE_DESCRIPTION((''),'2;1');
        FILE_NAME('','','','','','','');
        FILE_SCHEMA(('TOP_SCHEMA'));
        ENDSEC;
        DATA;
        #1=POINT(0.0,0.0,0.0);
        #2=POINT(1.0,0.0,0.0);
        #5=PATH(#1);
        #20=SEG(#1,#2);
        ENDSEC;
        END-ISO-10303-21;
      P21
    end

    let(:top_interpreter) do
      described_class.new(schema: top_schema, population: top_population)
    end

    def instance(population, id)
      Expressir::Eval::Values::Instance.new(
        id: id, record: population.instances["##{id}"],
      )
    end

    it "returns THIS_SCHEMA and THAT_SCHEMA roles for a USE'd entity (15.20 example)" do
      roles = this_interpreter.call("roles_of",
                                    [instance(this_population, "1")]).elements
      expect(roles).to contain_exactly(
        "THIS_SCHEMA.CIRCLE.CENTRE",
        "THIS_SCHEMA.LINE.START",
        "THAT_SCHEMA.LINE.START",
      )
      expect(roles).not_to include("THIS_SCHEMA.LINE.END",
                                   "THAT_SCHEMA.LINE.END")
    end

    it "distinguishes the attribute roles on the same imported entity (15.20 example)" do
      roles = this_interpreter.call("roles_of",
                                    [instance(this_population, "2")]).elements
      expect(roles).to contain_exactly("THIS_SCHEMA.LINE.END",
                                       "THAT_SCHEMA.LINE.END")
    end

    it "filters USEDIN by any interface-chained role name (15.26, 15.20)" do
      one = instance(this_population, "1")
      expect(this_interpreter.call("used_in", [one, "THIS_SCHEMA.LINE.START"])
        .elements.map(&:id)).to eq(["20"])
      expect(this_interpreter.call("used_in", [one, "THAT_SCHEMA.LINE.START"])
        .elements.map(&:id)).to eq(["20"])
      expect(this_interpreter.call("used_in", [one, "THIS_SCHEMA.LINE.END"])
        .elements).to eq([])
      expect(this_interpreter.call("used_in", [one, "THAT_SCHEMA.LINE.END"])
        .elements).to eq([])
      expect(this_interpreter.call("used_in", [one, ""])
        .elements.map(&:id)).to contain_exactly("10", "20")
    end

    it "returns the whole chained role-name set for chained USE interfaces (11.3, 15.20)" do
      roles = top_interpreter.call("top_roles",
                                   [instance(top_population, "1")]).elements
      expect(roles).to contain_exactly(
        "TOP_SCHEMA.PATH.FIRST",
        "TOP_SCHEMA.SEG.START",
        "MID_SCHEMA.LINE.START",
        "THIS_SCHEMA.LINE.START",
        "THAT_SCHEMA.LINE.START",
      )
      one = instance(top_population, "1")
      %w[TOP_SCHEMA.SEG.START MID_SCHEMA.LINE.START
         THIS_SCHEMA.LINE.START THAT_SCHEMA.LINE.START].each do |role|
        expect(top_interpreter.call("top_used", [one, role])
          .elements.map(&:id)).to eq(["20"]), role
      end
      expect(top_interpreter.call("top_used", [one, ""])
        .elements.map(&:id)).to contain_exactly("5", "20")
    end
  end
end
