# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "tmpdir"
require "fileutils"

RSpec.describe Expressir::Commands::ConcatCompare do
  def capture_stdout
    original = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = original
  end

  def write_shortforms(dir, label:, dep:, root:)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "dep.exp"), dep)
    root_path = File.join(dir, "root.exp")
    File.write(root_path, root)
    output = File.join(File.dirname(dir), "#{label}_concat.exp")
    capture_stdout do
      Expressir::Commands::Expand.new({ output: output }).run(root_path)
    end
    output
  end

  let(:base_dep) do
    <<~EXP
      SCHEMA dep;
      TYPE label = STRING; END_TYPE;
      TYPE old = INTEGER; END_TYPE;
      ENTITY d;
        id : label;
      END_ENTITY;
      END_SCHEMA;
    EXP
  end

  let(:base_root) do
    <<~EXP
      SCHEMA root;
      USE FROM dep (label);
      ENTITY r;
        x : label;
      END_ENTITY;
      END_SCHEMA;
    EXP
  end

  let(:revised_dep) do
    <<~EXP
      SCHEMA dep;
      TYPE label = STRING; END_TYPE;
      TYPE fresh = REAL; END_TYPE;
      ENTITY d;
        id : label;
      END_ENTITY;
      END_SCHEMA;
    EXP
  end

  let(:revised_root) do
    <<~EXP
      SCHEMA root;
      USE FROM dep (label);
      ENTITY r;
        x : label;
        y : INTEGER;
      END_ENTITY;
      ENTITY r2;
        code : INTEGER;
      END_ENTITY;
      END_SCHEMA;
    EXP
  end

  def expanded_pair(dir)
    base = write_shortforms(File.join(dir, "base"),
                            label: "base", dep: base_dep, root: base_root)
    revised = write_shortforms(File.join(dir, "revised"),
                               label: "revised", dep: revised_dep,
                               root: revised_root)
    [base, revised]
  end

  describe "expanded (concatenated) files" do
    it "compares the schema sets and their declarations" do
      Dir.mktmpdir("concat-compare-") do |dir|
        base, revised = expanded_pair(dir)
        report = File.join(dir, "report.xml")
        capture_stdout do
          described_class.new({ output: report }).run(base, revised)
        end
        xml = File.read(report)
        aggregate_failures do
          expect(xml).to include("<schema.changes>")
          expect(xml).to include(
            '<modified.object type="TYPE" name="fresh" classif="additive">',
          )
          expect(xml).to include(
            '<modified.object type="ENTITY" name="r2" classif="additive">',
          )
          expect(xml).to include(
            '<modified.object type="TYPE" name="old" classif="breaking">',
          )
          expect(xml).to include(
            '<modified.object type="ENTITY" name="r" classif="breaking">',
          )
          expect(xml).to include('name="root.r.y" classif="additive"')
        end
      end
    end

    it "matches compare byte-for-byte (a thin alias)" do
      Dir.mktmpdir("concat-alias-") do |dir|
        base, revised = expanded_pair(dir)
        alias_report = File.join(dir, "alias.xml")
        compare_report = File.join(dir, "compare.xml")
        capture_stdout do
          described_class.new({ output: alias_report }).run(base, revised)
          Expressir::Commands::Compare.new({ output: compare_report })
            .run(base, revised)
        end
        expect(File.read(alias_report)).to eq(File.read(compare_report))
      end
    end

    it "treats BASE as the reference and REVISED as the trial side" do
      Dir.mktmpdir("concat-order-") do |dir|
        base, revised = expanded_pair(dir)
        reversed = capture_stdout do
          described_class.new({}).run(revised, base)
        end
        aggregate_failures do
          expect(reversed).to include(
            '<modified.object type="TYPE" name="old" classif="additive">',
          )
          expect(reversed).to include(
            '<modified.object type="TYPE" name="fresh" classif="breaking">',
          )
        end
      end
    end

    it "emits an empty change set for identical artifacts" do
      Dir.mktmpdir("concat-same-") do |dir|
        base, = expanded_pair(dir)
        output = capture_stdout do
          described_class.new({}).run(base, base)
        end
        aggregate_failures do
          expect(output).to include("<schema.changes>")
          expect(output).not_to include("<modified.object")
        end
      end
    end

    it "also writes a PATCH_SCHEMA with --patch" do
      Dir.mktmpdir("concat-patch-") do |dir|
        base, revised = expanded_pair(dir)
        patch = File.join(dir, "changes.patch.exp")
        capture_stdout do
          described_class.new({ patch: patch }).run(base, revised)
        end
        aggregate_failures do
          expect(File.exist?(patch)).to be(true)
          expect(File.read(patch)).to include("PATCH_SCHEMA")
        end
      end
    end
  end

  describe "missing inputs" do
    it "reports missing reference and revised files" do
      Dir.mktmpdir("concat-missing-") do |dir|
        base, revised = expanded_pair(dir)
        aggregate_failures do
          expect do
            described_class.new({}).run("/nonexistent/base.exp", revised)
          end.to raise_error(Thor::Error, /reference file not found/)
          expect do
            described_class.new({}).run(base, "/nonexistent/revised.exp")
          end.to raise_error(Thor::Error, /revised file not found/)
        end
      end
    end
  end

  describe "CLI integration" do
    it "runs through the Thor command surface" do
      Dir.mktmpdir("concat-cli-") do |dir|
        base, revised = expanded_pair(dir)
        output = File.join(dir, "cli-report.xml")
        message = capture_stdout do
          Expressir::Cli.start(
            ["concat-compare", base, revised, "-o", output],
          )
        end
        aggregate_failures do
          expect(message).to include("report written to #{output}")
          expect(File.read(output)).to include("<schema.changes>")
        end
      end
    end
  end
end
