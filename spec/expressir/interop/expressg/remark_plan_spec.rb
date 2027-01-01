# frozen_string_literal: true

require "spec_helper"
require "digest"
require "tmpdir"

RSpec.describe Expressir::Interop::Expressg::RemarkPlan do
  def fixture_path(name)
    File.expand_path("../../../fixtures/expressg/#{name}.exp", __dir__)
  end

  let(:exp_path) { fixture_path("set_theory_schema") }
  let(:repository) { Expressir::Express::Parser.from_file(exp_path) }
  let(:schema) { repository.schemas.first }
  let(:base_dir) { File.dirname(exp_path) }
  let(:known) do
    Expressir::Interop::Expressg.known_schema_ids(
      schema, repository: repository
    )
  end
  let(:plan) do
    Expressir::Interop::Expressg::PagePlan.from_schema(
      schema, base_dir: base_dir, known_schemas: known,
              repository: repository
    )
  end
  let(:remark_plan) do
    described_class.new(
      schema, repository: repository, base_dir: base_dir,
              known_schemas: known, plan: plan
    )
  end

  def page_number_of(document)
    document["graph"]["id"][/-page-(\d+)\z/, 1].to_i
  end

  describe "pages from the fixture __expressg block" do
    it "maps each remark block to its image:: path, page and ordinals" do
      expect(remark_plan.pages.length).to eq(1)
      page = remark_plan.pages.first
      expect(page.path).to eq("set_theory_schemaexpg1.svg")
      expect(page.page).to eq(1)
      expect(page.ordinals).to eq((1..21).map(&:to_s))
      expect(page.diagram.anchor).to eq("set_theory_schema_expg1")
    end

    it "emits a valid DIM 0.2 page document with one hotspot per ordinal" do
      document = remark_plan.pages.first.document
      expect(Expressir::Interop::Expressg::Dim.errors(document)).to be_empty
      expect(document["dim"]).to eq("0.2")
      expect(document["title"]).to eq(
        "Complete entity level diagram of set_theory_schema (Page 1 of 1)",
      )
      expect(page_number_of(document)).to eq(1)
      links = document["graph"]["children"]
        .filter_map { |node| node.dig("link", "href") }
      expect(links.sort_by(&:to_i)).to eq((1..21).map(&:to_s))
    end

    it "reports the missing image diagnostic without rewriting the remark" do
      expect(remark_plan.diagnostics.map(&:code)).to eq([:missing_image])
      expect(remark_plan.pages.first.diagram.to_remark)
        .to eq(remark_plan.pages.first.diagram.raw)
    end
  end

  describe "blocks without an image:: path" do
    let(:no_image_plan) do
      Expressir::Interop::Expressg::PagePlan.from_remarks(
        schema_id: schema.id,
        remarks: ["[[demo_expg1]]\n[.svgmap]\n====\n\n" \
                  "* <<express:set_theory_schema.complement>>; 1\n===="],
        base_dir: base_dir, known_schemas: known
      )
    end
    let(:no_image_plan_writer) do
      described_class.new(
        schema, repository: repository, base_dir: base_dir,
                plan: no_image_plan
      )
    end

    it "keeps the page in plan order with a nil path and skips it on write" do
      expect(no_image_plan_writer.pages.length).to eq(1)
      expect(no_image_plan_writer.pages.first.path).to be_nil
      expect(no_image_plan_writer.diagnostics.map(&:code))
        .to include(:missing_image)

      Dir.mktmpdir do |dir|
        expect(no_image_plan_writer.write(root: dir)).to eq([])
        expect(Dir.children(dir)).to be_empty
      end
    end
  end

  describe "blocks without svgmap hotspots" do
    let(:mixed_plan) do
      Expressir::Interop::Expressg::PagePlan.from_remarks(
        schema_id: schema.id,
        remarks: [
          "[[demo_empty]]\n[.svgmap]\n====\n" \
          "image::empty.svg[]\n====",
          "[[demo_plain]]\n====\nimage::plain.svg[]\n====",
          "[[demo_one]]\n[.svgmap]\n====\n" \
          "image::one.svg[]\n\n" \
          "* <<express:set_theory_schema.complement>>; 1\n====",
        ],
        base_dir: base_dir, known_schemas: known
      )
    end
    let(:mixed_writer) do
      described_class.new(
        schema, repository: repository, base_dir: base_dir,
                plan: mixed_plan
      )
    end
    let(:renderer) { ExpressgTestRenderer::HrefRenderer.new }

    it "skips plain and empty-svgmap blocks, keeping only plannable pages" do
      expect(mixed_writer.pages.map { |page| page.diagram.anchor })
        .to eq(%w[demo_empty demo_plain demo_one])
      expect(mixed_writer.plannable_pages.map { |page| page.diagram.anchor })
        .to eq(["demo_one"])
      expect(mixed_writer.skipped_pages.map { |page| page.diagram.anchor })
        .to eq(%w[demo_empty demo_plain])
      expect(mixed_writer.diagnostics.map(&:code))
        .to include(:empty_svgmap, :missing_svgmap)
    end

    it "renders plannable pages without writing and never overwrites legacy " \
       "assets" do
      rendered = mixed_writer.render_pages(renderer: renderer)
      expect(rendered.length).to eq(1)
      rendered_page = rendered.first
      expect(rendered_page[:page].diagram.anchor).to eq("demo_one")
      expect(rendered_page[:svg]).to eq(
        %(<svg xmlns="http://www.w3.org/2000/svg"><a href="1"></a></svg>),
      )
      expect(rendered_page[:entry]).to eq(
        "path" => "one.svg",
        "sha256" => Digest::SHA256.hexdigest(rendered_page[:svg]),
        "page" => 3,
        "ordinals" => ["1"],
      )

      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "empty.svg"), "legacy-empty")
        File.write(File.join(dir, "plain.svg"), "legacy-plain")
        entries = mixed_writer.write(root: dir, renderer: renderer)
        expect(entries.map { |entry| entry["path"] }).to eq(["one.svg"])
        expect(File.binread(File.join(dir, "one.svg")))
          .to eq(rendered_page[:svg])
        expect(File.binread(File.join(dir, "empty.svg"))).to eq("legacy-empty")
        expect(File.binread(File.join(dir, "plain.svg"))).to eq("legacy-plain")
      end
    end
  end

  describe "image paths" do
    let(:escape_plan) do
      Expressir::Interop::Expressg::PagePlan.from_remarks(
        schema_id: schema.id,
        remarks: ["[[demo_expg1]]\n[.svgmap]\n====\n" \
                  "image::../escape.svg[]\n\n" \
                  "* <<express:set_theory_schema.complement>>; 1\n===="],
        base_dir: base_dir, known_schemas: known
      )
    end
    let(:escape_writer) do
      described_class.new(
        schema, repository: repository, base_dir: base_dir,
                plan: escape_plan
      )
    end

    it "refuses an image:: path that escapes the output root" do
      Dir.mktmpdir do |dir|
        root = File.join(dir, "out")
        expect { escape_writer.write(root: root) }
          .to raise_error(Expressir::Interop::Expressg::Error,
                          %r{image path "\.\./escape\.svg" escapes the output root})
      end
    end
  end

  describe "etassia rendering (gated on a DIM 0.2 engine)" do
    it "writes the page SVG at its image:: path and records the manifest entry" do
      Dir.mktmpdir do |dir|
        entries = begin
          remark_plan.write(root: dir)
        rescue Expressir::Interop::Expressg::Renderer::UnavailableError,
               Expressir::Interop::Expressg::Renderer::UnsupportedError => e
          skip "etassia DIM 0.2 renderer not available: #{e.message}"
        end

        target = File.join(dir, "set_theory_schemaexpg1.svg")
        expect(File.file?(target)).to be(true)
        svg = File.binread(target)
        expect(svg).to start_with("<svg")

        expect(entries.length).to eq(1)
        entry = entries.first
        expect(entry.keys).to eq(%w[path sha256 page ordinals])
        expect(entry["path"]).to eq("set_theory_schemaexpg1.svg")
        expect(entry["sha256"]).to eq(Digest::SHA256.hexdigest(svg))
        expect(entry["page"]).to eq(1)
        expect(entry["ordinals"]).to eq((1..21).map(&:to_s))
      end
    end
  end

  describe "real iso-10303 sample (read-only)" do
    let(:corpus_exp) do
      root = ENV["ISO_10303_SCHEMAS"] || "/Users/mulgogi/src/mn/iso-10303/schemas"
      File.join(root, "resources/set_theory_schema/set_theory_schema.exp")
    end

    it "plans the corpus page without touching the corpus" do
      skip "iso-10303 sample not available" unless File.file?(corpus_exp)

      corpus_repo = Expressir::Express::Parser.from_file(corpus_exp)
      corpus_schema = corpus_repo.schemas.first
      corpus_dir = File.dirname(corpus_exp)
      corpus_known = Expressir::Interop::Expressg.known_schema_ids(
        corpus_schema, repository: corpus_repo
      )
      writer = described_class.new(
        corpus_schema, repository: corpus_repo, base_dir: corpus_dir,
                       known_schemas: corpus_known
      )
      expect(writer.pages.length).to eq(1)
      page = writer.pages.first
      expect(page.path).to eq("set_theory_schemaexpg1.svg")
      expect(page.ordinals).to eq((1..21).map(&:to_s))
      expect(writer.diagnostics).to eq([])
      expect(Expressir::Interop::Expressg::Dim.errors(page.document))
        .to be_empty

      image_path = File.join(corpus_dir, page.path)
      before = File.binread(image_path)
      writer.pages
      expect(File.binread(image_path)).to eq(before)
    end
  end
end
