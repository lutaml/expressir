# frozen_string_literal: true

require "spec_helper"
require "tempfile"

RSpec.describe Expressir::Express::SchemaDot do
  def parse_repository(sources)
    files = sources.map do |name, source|
      f = Tempfile.new(["#{name}2", ".exp"])
      f.write(source)
      f.close
      f
    end
    repository = Expressir::Express::Parser.from_files(files.map(&:path),
                                                       skip_references: true)
    files.each(&:unlink)
    repository
  end

  let(:repository) do
    parse_repository(
      "single" => <<~EXP,
        SCHEMA single;
          CONSTANT the_const : INTEGER := 1; END_CONSTANT;
          TYPE color = ENUMERATION OF (red, green); END_TYPE;
          TYPE shape = SELECT (product, color); END_TYPE;
          ENTITY product
            SUBTYPE OF (base);
            unit : shape;
          END_ENTITY;
          ENTITY base;
            id : STRING;
          END_ENTITY;
          FUNCTION f : INTEGER; RETURN(1); END_FUNCTION;
          PROCEDURE p; END_PROCEDURE;
        END_SCHEMA;
      EXP
    )
  end

  let(:schema) { repository.schemas.first }

  it "reports the declaration inventory in the header" do
    text = described_class.new(schema).write
    aggregate_failures do
      expect(text).to include("// Schema:             single")
      expect(text).to include("// Entities:           2")
      expect(text).to include("// Functions:          1")
      expect(text).to include("// Procedures:         1")
      expect(text).to include("// Rules:              0")
      expect(text).to include("// Subtype_Constraint: 0")
      expect(text).to include("// Type:               2")
    end
  end

  it "groups nodes by kind with eengine colors" do
    text = described_class.new(schema).write
    aggregate_failures do
      expect(text).to include("node [shape=rectangle,color=blue];")
      expect(text).to include("te_color [label=\"TYPE ENUMERATION\\ncolor\"]")
      expect(text).to include("ts_shape [label=\"TYPE SELECT\\nshape\"]")
      expect(text).to include("node [shape=rectangle,color=red];")
      expect(text).to include("e_product [label=\"product\"]")
      expect(text).to include("f_f [label=\"Function\\nf_f\"]")
      expect(text).to include("p_p [label=\"Procedure\\np_p\"]")
      # Constants count in the header but are not node groups (the
      # eengine :schema graph carries no c_ group).
      expect(text).not_to include("c_the_const [label=")
    end
  end

  it "emits supertype edges (dotted red) and select edges (solid blue)" do
    text = described_class.new(schema).write
    aggregate_failures do
      expect(text).to include("edge [color=red,label=\"subtype\",style=dotted];")
      expect(text).to include("e_base -> e_product;")
      expect(text).to include("edge [color=blue,label=\"\",style=solid];")
      expect(text).to include("ts_shape -> e_product;")
      expect(text).to include("ts_shape -> te_color;")
    end
  end
end
