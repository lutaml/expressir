# frozen_string_literal: true

require "spec_helper"
require "expressir/p21/parser"

RSpec.describe Expressir::Express::DataDot do
  let(:source) do
    <<~P21
      ISO-10303-21;
      HEADER;
      FILE_NAME('demo data set');
      FILE_SCHEMA(('DEMO'));
      ENDSEC;
      DATA;
      #1=POINT(1.5);
      #2=LINE(#1);
      #3=(POINT(2.0)OTHER(3));
      ENDSEC;
      END-ISO-10303-21;
    P21
  end

  let(:population) { Expressir::P21::Parser.parse(source) }

  it "draws entity nodes, instance nodes and both edge kinds" do
    text = described_class.new(population, name: "demo data set").write
    aggregate_failures do
      expect(text).to include("digraph demo-data-set {")
      expect(text).to include("e_point [label=\"POINT\",shape=ellipse,color=red];")
      expect(text).to include("i1 [label=\"#1\",shape=box,color=magenta];")
      # entity -> instance (red) and used-in (blue dotted arrowhead)
      expect(text).to include("e_point -> i1 [color=red];\n")
      expect(text).to include("i2 -> i1 [arrowhead=dot,color=blue];\n")
    end
  end

  it "renders complex instances as magenta subgraph clusters" do
    text = described_class.new(population, name: "p").write
    aggregate_failures do
      expect(text).to include("subgraph cluster_3 {\n")
      expect(text).to include("  label=\"#3\";\n")
      expect(text).to include("  e3p1 [label=\"POINT\",shape=box];\n")
      expect(text).to include("  e3p2 [label=\"OTHER\",shape=box];\n")
      expect(text).to include("e_point -> cluster_3 [color=red];")
      expect(text).to include("e_other -> cluster_3 [color=red];")
    end
  end
end
