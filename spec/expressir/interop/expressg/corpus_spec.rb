# frozen_string_literal: true

require "spec_helper"
require "digest"
require "fileutils"
require "json"
require "tmpdir"
require "yaml"

RSpec.describe Expressir::Interop::Expressg::Corpus do
  let(:root) { Dir.mktmpdir("expressg-corpus") }
  let(:renderer) { ExpressgTestRenderer::HrefRenderer.new }

  after do
    FileUtils.remove_entry(root) if root && Dir.exist?(root)
  end

  def build_corpus(dir)
    File.write(File.join(dir, "demo.exp"), <<~EXP)
      SCHEMA demo;
        (*"demo.__expressg"
        [[demo_expg1]]
        [.svgmap]
        ====
        image::demoexpg1.svg[]

        * <<express:demo.a>>; 1
        * <<express:demo.b>>; 2
        ====
        *)
        (*"demo.__expressg"
        [[demo_expg2]]
        [.svgmap]
        ====
        image::demoexpg2.svg[]
        ====
        *)
        ENTITY a; x : INTEGER; END_ENTITY;
        ENTITY b; y : STRING; END_ENTITY;
      END_SCHEMA;
    EXP
    File.write(File.join(dir, "demoexpg1.svg"), "<svg/>")
    File.write(File.join(dir, "demoexpg2.svg"), "<svg/>")
    File.write(File.join(dir, "orphan.exp"), <<~EXP)
      (*"ghost.__expressg"
      [[ghost_expg1]]
      [.svgmap]
      ====
      image::ghostexpg1.svg[]

      * <<express:demo.a>>; 1
      ====
      *)
    EXP
    File.write(File.join(dir, "plain.exp"), <<~EXP)
      SCHEMA plain; ENTITY p; END_ENTITY; END_SCHEMA;
    EXP
  end

  before { build_corpus(root) }

  it "checks plans and DIM documents without rendering or writing" do
    before_children = Dir.children(root).sort
    before_bytes = before_children.to_h do |name|
      [name, File.binread(File.join(root, name))]
    end
    report = described_class.new(root: root, render: false).run

    aggregate_failures do
      expect(Dir.children(root).sort).to eq(before_children)
      before_children.each do |name|
        expect(File.binread(File.join(root, name)))
          .to eq(before_bytes[name])
      end
      expect(report["clean"]).to be(true)
      expect(report["files"]).to eq(
        "targets" => 2, "with_blocks" => 2, "parsed" => 1, "orphan" => 1,
      )
      expect(report["blocks"]).to eq(
        "total" => 3, "planned" => 1, "skipped" => 2,
      )
      expect(report["pages"]).to eq("rendered" => 0, "written" => 0)
      expect(report["diagnostics"]).to include(
        "empty_svgmap" => 1, "missing_svgmap" => 0,
        "missing_image" => 1, "unknown_schema" => 0
      )
      expect(report["skipped_blocks"].map do |entry|
        [entry["file"], entry["anchor"], entry["reason"]]
      end).to eq([
                   ["demo.exp", "demo_expg2", "empty_svgmap"],
                   ["orphan.exp", "ghost_expg1", "no_schema"],
                 ])
      expect(report["skipped_blocks"].first["image"])
        .to eq("demoexpg2.svg")
      expect(report["dim_errors"]).to eq([])
      expect(report["hotspot_mismatches"]).to eq([])
      expect(report["render_failures"]).to eq([])
      expect(report["svg_hotspot_mismatches"]).to eq([])
    end
  end

  it "renders plannable pages through the renderer and records manifest " \
     "entries" do
    corpus = described_class.new(root: root, renderer: renderer)
    report = corpus.run

    expect(report["clean"]).to be(true)
    expect(report["pages"]).to eq("rendered" => 1, "written" => 0)
    expect(corpus.entries.length).to eq(1)
    entry = corpus.entries.first
    expected_svg = %(<svg xmlns="http://www.w3.org/2000/svg">) +
      %(<a href="1"></a><a href="2"></a></svg>)
    expect(entry).to eq(
      "path" => "demoexpg1.svg",
      "sha256" => Digest::SHA256.hexdigest(expected_svg),
      "page" => 1,
      "ordinals" => %w[1 2],
    )
  end

  it "flags SVG hotspot markers that do not match the svgmap ordinals" do
    dropping = ExpressgTestRenderer::HrefRenderer.new(
      pattern: ->(hrefs) { hrefs.drop(1) },
    )
    report = described_class.new(root: root, renderer: dropping).run

    expect(report["clean"]).to be(false)
    mismatch = report["svg_hotspot_mismatches"].first
    expect(mismatch).to include(
      "file" => "demo.exp", "schema" => "demo", "anchor" => "demo_expg1",
      "missing" => ["1"], "extra" => []
    )
  end

  it "writes page SVGs at their relative image:: paths and a sorted " \
     "manifest" do
    out = File.join(root, "out")
    corpus = described_class.new(root: root, output_dir: out,
                                 renderer: renderer)
    report = corpus.run

    expect(report["clean"]).to be(true)
    expect(report["pages"]).to eq("rendered" => 1, "written" => 1)
    expect(report["manifest"]).to eq(File.join(out, "manifest.json"))
    expect(report["manifest_entries"]).to eq(1)
    svg = File.binread(File.join(out, "demoexpg1.svg"))
    expect(svg).to eq(%(<svg xmlns="http://www.w3.org/2000/svg">) +
      %(<a href="1"></a><a href="2"></a></svg>))
    manifest = JSON.parse(File.read(File.join(out, "manifest.json")))
    expect(manifest).to eq(corpus.entries)
    expect(manifest.first["sha256"]).to eq(Digest::SHA256.hexdigest(svg))
    expect(File.exist?(File.join(out, "demoexpg2.svg"))).to be(false)
    expect(File.exist?(File.join(out, "ghostexpg1.svg"))).to be(false)
  end

  it "restricts targets to the schemas named in schema manifests" do
    manifest = File.join(root, "schemas.yml")
    File.write(manifest, <<~YAML)
      ---
      schemas:
        demo:
          path: demo.exp
    YAML

    report = described_class.new(
      root: root, manifests: [manifest], render: false,
    ).run

    expect(report["clean"]).to be(true)
    expect(report["files"]).to eq(
      "targets" => 1, "with_blocks" => 1, "parsed" => 1, "orphan" => 0,
    )
    expect(report["blocks"]).to eq(
      "total" => 2, "planned" => 1, "skipped" => 1,
    )
    expect(report["skipped_blocks"].map { |entry| entry["reason"] })
      .to eq(["empty_svgmap"])
  end

  it "compares the regenerated manifest with an expected manifest" do
    out = File.join(root, "out")
    described_class.new(root: root, output_dir: out, renderer: renderer).run
    manifest_path = File.join(out, "manifest.json")

    check = described_class.new(
      root: root, renderer: renderer, expected_manifest: manifest_path,
    ).run
    expect(check["clean"]).to be(true)
    expect(check["manifest_drift"]).to include(
      "path" => manifest_path, "missing" => [], "extra" => [],
      "changed" => [], "clean" => true
    )

    altered = JSON.parse(File.read(manifest_path))
    altered.first["sha256"] = "0" * 64
    altered_path = File.join(root, "altered-manifest.json")
    File.write(altered_path, JSON.pretty_generate(altered))
    drifted = described_class.new(
      root: root, renderer: renderer, expected_manifest: altered_path,
    ).run
    expect(drifted["clean"]).to be(false)
    expect(drifted["manifest_drift"]["changed"]).to eq(["demoexpg1.svg"])
  end

  it "reports parse failures and keeps checking the rest of the corpus" do
    File.write(File.join(root, "broken.exp"), <<~EXP)
      SCHEMA broken;
        (*"broken.__expressg"
        [[broken_expg1]]
        [.svgmap]
        ====
        image::brokenexpg1.svg[]

        * <<express:broken.e>>; 1
        ====
        *)
        ENTITY e; x : ; END_ENTITY;
      END_SCHEMA;
    EXP

    report = described_class.new(root: root, renderer: renderer).run

    expect(report["clean"]).to be(false)
    expect(report["parse_failures"].map { |entry| entry["file"] })
      .to eq(["broken.exp"])
    expect(report["pages"]).to eq("rendered" => 1, "written" => 0)
  end

  it "refuses to write when rendering is disabled" do
    expect do
      described_class.new(root: root, render: false,
                          output_dir: File.join(root, "out"))
    end.to raise_error(Expressir::Interop::Expressg::Error,
                       /requires rendering/)
  end

  it "reports an image path that escapes the corpus root" do
    File.write(File.join(root, "escaping.exp"), <<~EXP)
      SCHEMA escaping;
        (*"escaping.__expressg"
        [[escaping_expg1]]
        [.svgmap]
        ====
        image::../escape.svg[]

        * <<express:escaping.e>>; 1
        ====
        *)
        ENTITY e; END_ENTITY;
      END_SCHEMA;
    EXP

    report = described_class.new(root: root, renderer: renderer).run

    expect(report["clean"]).to be(false)
    expect(report["parse_failures"].map { |entry| entry["error"] }.join)
      .to include("escapes the corpus root")
  end
end
