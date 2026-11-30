# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "tmpdir"
require "fileutils"

# TODO.compat/01: `expressir compare` emits the schema.changes
# interchange report, and the existing changes importer reads it back
# — the round trip proves the two-way street.
OLD_EXPRESS = <<~EXPRESS
  SCHEMA demo;
    ENTITY a;
      x : INTEGER;
    END_ENTITY;
  END_SCHEMA;
EXPRESS

NEW_EXPRESS = <<~EXPRESS
  SCHEMA demo;
    ENTITY a;
      x : INTEGER;
      y : STRING;
    END_ENTITY;
    ENTITY b;
      code : INTEGER;
    END_ENTITY;
  END_SCHEMA;
EXPRESS

RSpec.describe Expressir::Commands::Compare do
  def run_compare(dir)
    base = File.join(dir, "base.exp")
    revised = File.join(dir, "revised.exp")
    File.write(base, OLD_EXPRESS)
    File.write(revised, NEW_EXPRESS)
    report = File.join(dir, "report.xml")
    described_class.new({ output: report }).run(base, revised)
    File.read(report)
  end

  let(:report_xml) do
    Dir.mktmpdir do |dir|
      run_compare(dir)
    end
  end

  it "emits the schema.changes interchange shape" do
    expect(report_xml).to include("<schema.changes>")
    expect(report_xml).to include("<schema.additions>")
    # the classif attribute rides the classification (TODO.compat/06)
    expect(report_xml)
      .to include('<modified.object type="ENTITY" name="b" classif="additive">')
    expect(report_xml).to include("<schema.modifications>")
  end

  it "round trips through the changes importer" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "report.xml"), report_xml)
      result = Expressir::Commands::ChangesImportEengine.call(
        File.join(dir, "report.xml"), nil, "demo", 1
      )
      version = result.versions[0]
      names = version.additions.map(&:name)
      expect(names).to include("b")
      modifications = version.modifications.map(&:name)
      expect(modifications).to include("demo.a.y")
    end
  end

  it "emits deterministically" do
    first = nil
    second = nil
    Dir.mktmpdir do |dir|
      first = run_compare(dir)
    end
    Dir.mktmpdir do |dir|
      second = run_compare(dir)
    end
    expect(second).to eq(first)
  end

  # The compare→patch loop: the generated PATCH_SCHEMA applied to the
  # base lands the revised declarations (the eengine compare/patch
  # pair). Exercised through generate_patch directly so the proof
  # stays independent of the XML adapter availability.
  context "with --patch (the compare→patch loop)" do
    let(:base_exp) do
      <<~EXPRESS
        SCHEMA demo;
          ENTITY a;
            x : INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    let(:revised_exp) do
      <<~EXPRESS
        SCHEMA demo;
          ENTITY a;
            x : INTEGER;
            y : STRING;
          END_ENTITY;
          ENTITY b;
            code : INTEGER;
          END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    def patched_schema(dir)
      base = File.join(dir, "base.exp")
      revised = File.join(dir, "revised.exp")
      File.write(base, base_exp)
      File.write(revised, revised_exp)
      base_repo = Expressir::Express::Parser.from_file(base, skip_references: true)
      revised_repo = Expressir::Express::Parser.from_file(revised, skip_references: true)
      patch_text = Expressir::Commands::Compare.new({}).send(:generate_patch, base_repo, revised_repo)
      Expressir::Express::PatchSchema.apply(base_repo, patch_text)
    end

    it "applies the generated patch onto the base" do
      Dir.mktmpdir do |dir|
        schema = patched_schema(dir)
        aggregate_failures do
          expect(schema.entities.map { |e| e.id.downcase }).to contain_exactly("a", "b")
          entity_a = schema.entities.find { |e| e.id.downcase == "a" }
          expect(entity_a.attributes.map { |at| at.id.downcase })
            .to contain_exactly("x", "y")
          expect(patch_text_probe(dir)).to include("TARGET demo;")
        end
      end
    end

    def patch_text_probe(dir)
      base = File.join(dir, "base.exp")
      revised = File.join(dir, "revised.exp")
      File.write(base, base_exp)
      File.write(revised, revised_exp)
      base_repo = Expressir::Express::Parser.from_file(base, skip_references: true)
      revised_repo = Expressir::Express::Parser.from_file(revised, skip_references: true)
      Expressir::Commands::Compare.new({}).send(:generate_patch, base_repo, revised_repo)
    end
  end
end
