# frozen_string_literal: true

require "spec_helper"
require "expressir"

# Issue #1099: the Ruby xref lane accumulates used-in entries once per
# referencing instance (a hash/set pass instead of an Array#include?
# scan per reference). These examples pin the report format, the
# duplicate-reference collapse and reference discovery through complex
# records, arrays and typed parameters.
RSpec.describe Expressir::Mcp::Xref do
  let(:schema_source) do
    <<~EXP
      SCHEMA xref_demo;
        ENTITY node; label : STRING; link : node; END_ENTITY;
        ENTITY hub; refs : LIST [0:?] OF node; owner : node; END_ENTITY;
        ENTITY pair; a : node; b : node; END_ENTITY;
      END_SCHEMA;
    EXP
  end

  let(:model) do
    Expressir::Express::Parser.from_exp(schema_source, skip_references: true)
  end

  let(:population) do
    Expressir::P21::Parser.parse(<<~P21)
      ISO-10303-21;
      HEADER;
      FILE_NAME('d','t',('a'),('o'),'p','s','a');
      FILE_SCHEMA(('xref_demo'));
      ENDSEC;
      DATA;
      #1=NODE('hub0',$);
      #2=NODE('hub1',#1);
      #3=HUB((#1,#1,#2,#1),#2);
      #4=PAIR(#1,#2);
      #5=(PAIR(#1,#2)NODE('pair',$));
      ENDSEC;
      END-ISO-10303-21;
    P21
  end

  it "lists each referencing instance once and reverses instance order" do
    report = described_class.ruby_report(model, population)
    lines = report.lines.grep(/^  refs:/).map(&:chomp)
    expect(lines).to eq([
                          "  refs: #5<NODE+PAIR>,#4<PAIR>,#3<HUB>,#2<NODE>",
                          "  refs: #5<NODE+PAIR>,#4<PAIR>,#3<HUB>",
                          "  refs: <<None>>",
                          "  refs: <<None>>",
                          "  refs: <<None>>",
                        ])
  end

  it "collapses repeated references from one instance to one target" do
    used_in = described_class.build_used_in(population.instances)
    expect(used_in.fetch("#1")).to eq(%w[#2 #3 #4 #5])
    expect(used_in.fetch("#2")).to eq(%w[#3 #4 #5])
    expect(used_in.key?("#5")).to be(false)
  end

  it "collects references through arrays, typed values and complex records" do
    instances = {
      "#1" => Expressir::P21::Record.new("NODE", ["a", :unset]),
      "#2" => Expressir::P21::Record.new("NODE", ["b", "#1"]),
      "#3" => Expressir::P21::Record.new(
        "HUB",
        [[Expressir::P21::TypedValue.new("PAIR", ["#1", "#2"]),
          ["#2", "#1"]], "#2"],
      ),
      "#4" => Expressir::P21::ComplexRecord.new([
                                                  Expressir::P21::Record.new("PAIR", ["#1", "#2"]),
                                                  Expressir::P21::Record.new("NODE", ["p", :unset]),
                                                ]),
    }
    used_in = described_class.build_used_in(instances)
    expect(used_in.fetch("#1")).to eq(%w[#2 #3 #4])
    expect(used_in.fetch("#2")).to eq(%w[#3 #4])
  end

  it "renders a report for a hand-built population" do
    instances = {
      "#1" => Expressir::P21::Record.new("NODE", ["a", :unset]),
      "#2" => Expressir::P21::Record.new("NODE", ["b", "#1"]),
      "#3" => Expressir::P21::Record.new(
        "HUB",
        [[Expressir::P21::TypedValue.new("PAIR", ["#1", "#2"]),
          ["#2", "#1"]], "#2"],
      ),
    }
    population = Expressir::P21::Population.new(instances: instances)
    report = described_class.ruby_report(model, population)
    expect(report.scan(/^#\d+=/).size).to eq(3)
    expect(report).to include(
      "  refs: #3<HUB>,#2<NODE>",
    )
  end
end
