# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

RSpec.describe Expressir::Interop::Expressg::Survey do
  describe "a small remark tree" do
    let!(:root) do
      dir = Dir.mktmpdir("expressg-survey")
      File.write(File.join(dir, "demo.exp"), <<~EXP)
        SCHEMA demo;
        END_SCHEMA;

        (*"demo.__expressg"
        [[demo_expg1]]
        [.svgmap]
        ====
        image::demoexpg1.svg[]

        * <<express:demo.a>>; 1
        * <<express:demo.a>>; 2
        ====
        *)
      EXP
      File.write(File.join(dir, "demoexpg1.svg"), "<svg/>")
      File.write(File.join(dir, "other.exp"), <<~EXP)
        SCHEMA other;
        END_SCHEMA;

        (*"other.__expressg"
        [[other_expg1]]
        [.svgmap]
        ====
        image::missing.svg[]

        * <<express:demo.a>>; 1
        * <<express:demo.a>>; 2
        * <<express:demo.a>>; 2
        * <<express:demo.a>; 4
        * <<express:ghost.x>>; 5
        ====
        *)
      EXP
      File.write(File.join(dir, "plain.exp"), <<~EXP)
        SCHEMA plain;
        END_SCHEMA;

        (*"plain.__expressg"
        [[plain_expg1]]
        ====
        image::plain.svg[]
        ====
        *)
      EXP
      dir
    end

    after do
      FileUtils.remove_entry(root) if root && Dir.exist?(root)
    end

    it "tallies blocks, hotspots, images and PagePlan diagnostics" do
      report = described_class.new(root: root).run

      aggregate_failures do
        expect(report["files"]).to eq(3)
        expect(report["files_with_blocks"]).to eq(3)
        expect(report["blocks"]).to eq(3)
        expect(report["hotspots"]).to eq(7)
        expect(report["plain_blocks"]).to eq(1)
        expect(report["images"]).to eq(
          "referenced" => 3, "present" => 1, "missing" => 2,
        )
        expect(report["svg_files"]).to eq(1)
        expect(report["diagnostics"]).to eq(
          "missing_image" => 2,
          "non_contiguous_ordinals" => 1,
          "duplicate_ordinal" => 1,
          "malformed_target" => 1,
          "unknown_schema" => 1,
          "missing_svgmap" => 1,
          "malformed_svgmap_line" => 0,
          "empty_svgmap" => 0,
        )
        expect(report["roundtrip_failures"]).to eq([])
      end
    end

    it "flags every diagnostic with its schema, anchor and file" do
      report = described_class.new(root: root).run
      flagged = report["flagged"]
      unknown = flagged.find { |entry| entry["code"] == "unknown_schema" }
      expect(unknown).to include(
        "schema_id" => "other",
        "anchor" => "other_expg1",
        "file" => "other.exp",
      )
      expect(unknown["message"]).to include("ghost")
      expect(flagged.map { |entry| entry["code"] }).to include(
        "missing_image", "non_contiguous_ordinals", "duplicate_ordinal",
        "malformed_target", "unknown_schema", "missing_svgmap"
      )
    end

    it "derives the known-schema set from SCHEMA declarations" do
      survey = described_class.new(root: root)
      expect(survey.known_schema_ids.sort).to eq(%w[demo other plain])
    end
  end

  describe "real iso-10303 sample (read-only)" do
    let(:sample_dir) do
      root = ENV["ISO_10303_SCHEMAS"] || "/Users/mulgogi/src/mn/iso-10303/schemas"
      File.join(root, "resources/set_theory_schema")
    end

    it "surveys the schema directory without modifying it" do
      skip "iso-10303 sample not available" unless Dir.exist?(sample_dir)

      report = described_class.new(root: sample_dir).run
      aggregate_failures do
        expect(report["files"]).to eq(1)
        expect(report["blocks"]).to eq(1)
        expect(report["hotspots"]).to eq(21)
        expect(report["images"]).to eq(
          "referenced" => 1, "present" => 1, "missing" => 0,
        )
        expect(report["diagnostics"]["missing_image"]).to eq(0)
        expect(report["diagnostics"]["non_contiguous_ordinals"]).to eq(0)
        # The directory is surveyed alone: targets in the two imported
        # schemas cannot be known from this tree, so the block is flagged.
        expect(report["diagnostics"]["unknown_schema"]).to eq(1)
        expect(report["roundtrip_failures"]).to eq([])
      end
    end
  end
end
