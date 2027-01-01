# frozen_string_literal: true

require "spec_helper"
require "digest"
require "fileutils"
require "json"
require "tmpdir"

RSpec.describe Expressir::Commands::ExportExpressg do
  def fixture_path(name)
    File.expand_path("../../fixtures/expressg/#{name}.exp", __dir__)
  end

  def validate_dim_schema(document)
    begin
      require "json_schemer"
    rescue LoadError
      skip "json_schemer not available"
    end
    schema_path = ENV["DIM_0_2_SCHEMA"] || File.expand_path(
      "../../../../../etassia/docs/dim/dim-0.2.schema.json", __dir__
    )
    skip "dim-0.2.schema.json not available" unless File.exist?(schema_path)

    schemer = JSONSchemer.schema(File.read(schema_path))
    errors = schemer.validate(document).to_a
    expect(errors).to be_empty, errors.map { |e| e["error"] }.join("\n")
  end

  def write_two_schema(dir)
    path = File.join(dir, "two.exp")
    File.write(path, <<~EXP)
      SCHEMA alpha;
        ENTITY a; x : STRING; END_ENTITY;
      END_SCHEMA;
      SCHEMA beta;
        ENTITY b; y : INTEGER; END_ENTITY;
      END_SCHEMA;
    EXP
    path
  end

  def capture_streams(&block)
    stdout = nil
    stderr = capture_stderr do
      stdout = capture_stdout(&block)
    end
    [stdout, stderr]
  end

  def with_env(values)
    saved = values.to_h { |key, _| [key, ENV.fetch(key, nil)] }
    values.each { |key, value| ENV[key] = value }
    yield
  ensure
    saved.each do |key, value|
      value.nil? ? ENV.delete(key) : ENV[key] = value
    end
  end

  describe "entity-level DIM 0.2 (default)" do
    it "writes a valid DIM 0.2 document of the first schema to stdout" do
      Dir.mktmpdir do |dir|
        exp = write_two_schema(dir)
        output = capture_stdout { described_class.new({}).run(exp) }
        document = JSON.parse(output)

        aggregate_failures do
          expect(document["dim"]).to eq("0.2")
          expect(document["notation"]).to eq("express-g")
          expect(document["title"]).to eq(
            "Complete entity level diagram of alpha (Page 1 of 1)",
          )
          ids = document.dig("graph", "children").map { |n| n["id"] }
          expect(ids).to include("entity-a")
          expect(ids).not_to include("entity-b")
          expect(Expressir::Interop::Expressg::Dim.errors(document))
            .to be_empty
        end
        validate_dim_schema(document)
      end
    end

    it "selects a schema with --schema and writes to --output" do
      Dir.mktmpdir do |dir|
        exp = write_two_schema(dir)
        out = File.join(dir, "beta.json")
        output = capture_stdout do
          described_class.new({ schema: "beta", output: out }).run(exp)
        end
        document = JSON.parse(File.read(out))

        aggregate_failures do
          expect(output).to include("written to #{out}")
          expect(document["title"]).to include("diagram of beta")
          ids = document.dig("graph", "children").map { |n| n["id"] }
          expect(ids).to include("entity-b")
          expect(ids).not_to include("entity-a")
        end
      end
    end

    it "rejects an unknown --schema" do
      Dir.mktmpdir do |dir|
        exp = write_two_schema(dir)
        expect { described_class.new({ schema: "nope" }).run(exp) }
          .to raise_error(Thor::Error, /no schema 'nope' in/)
      end
    end
  end

  describe "schema-level scope" do
    it "emits schema boxes and interface lines for the selected schema" do
      Dir.mktmpdir do |dir|
        exp = File.join(dir, "iface.exp")
        File.write(exp, <<~EXP)
          SCHEMA lib;
            ENTITY widget; END_ENTITY;
          END_SCHEMA;
          SCHEMA app;
            USE FROM lib (widget);
            ENTITY e; END_ENTITY;
          END_SCHEMA;
        EXP
        output = capture_stdout do
          described_class.new({ scope: "schema", schema: "app" }).run(exp)
        end
        document = JSON.parse(output)

        aggregate_failures do
          expect(document["title"]).to eq(
            "Complete schema level diagram of app, lib (Page 1 of 1)",
          )
          expect(document.dig("graph", "children").map { |n| n["id"] })
            .to eq(%w[schema-app schema-lib])
          expect(document.dig("graph", "edges").length).to eq(1)
          expect(Expressir::Interop::Expressg::Dim.errors(document))
            .to be_empty
        end
      end
    end

    it "includes unparsed interface targets as schema symbols" do
      Dir.mktmpdir do |dir|
        exp = File.join(dir, "external.exp")
        File.write(exp, <<~EXP)
          SCHEMA app2;
            REFERENCE FROM external_schema (thing);
            ENTITY e; END_ENTITY;
          END_SCHEMA;
        EXP
        output = capture_stdout do
          described_class.new({ scope: "schema", schema: "app2" }).run(exp)
        end
        document = JSON.parse(output)
        expect(document.dig("graph", "children").map { |n| n["id"] })
          .to eq(%w[schema-app2 schema-external_schema])
      end
    end
  end

  describe "page documents" do
    let(:set_theory) { fixture_path("set_theory_schema") }

    it "emits one page document for --page N" do
      output, stderr = capture_streams do
        described_class.new({ page: "1" }).run(set_theory)
      end
      expect(stderr).to include("missing_image")
      document = JSON.parse(output)
      aggregate_failures do
        expect(document["graph"]["id"]).to eq(
          "schema-set_theory_schema-page-1",
        )
        expect(document["title"]).to eq(
          "Complete entity level diagram of set_theory_schema (Page 1 of 1)",
        )
        expect(document.dig("graph", "children")
          .filter_map { |n| n.dig("link", "href") }.length).to eq(21)
        expect(Expressir::Interop::Expressg::Dim.errors(document))
          .to be_empty
      end
      validate_dim_schema(document)
    end

    it "emits an array for --page all" do
      output = nil
      capture_stderr do
        output = capture_stdout do
          described_class.new({ page: "all" }).run(set_theory)
        end
      end
      documents = JSON.parse(output)
      expect(documents).to be_an(Array)
      expect(documents.length).to eq(1)
      expect(documents.first.dig("graph", "id"))
        .to eq("schema-set_theory_schema-page-1")
    end

    it "uses the automatic page plan for --all-pages even with remarks" do
      documents = nil
      capture_stderr do
        output = capture_stdout do
          described_class.new({ all_pages: true }).run(set_theory)
        end
        documents = JSON.parse(output)
      end
      expect(documents).to be_an(Array)
      expect(documents).not_to be_empty
      documents.each do |document|
        expect(Expressir::Interop::Expressg::Dim.errors(document)).to be_empty
        linked = document.dig("graph", "children")
          .filter_map { |node| node.dig("link", "href") }
        expect(linked).to eq([])
      end
      expect(documents.first["title"])
        .to include("Complete entity level diagram of set_theory_schema")
    end

    it "rejects a page number that does not exist" do
      expect { described_class.new({ page: "2" }).run(set_theory) }
        .to raise_error(Thor::Error, /no page 2 in schema set_theory_schema \(pages: 1\)/)
    end

    it "rejects malformed page selections" do
      aggregate_failures do
        expect { described_class.new({ page: "0" }).run(set_theory) }
          .to raise_error(Thor::Error, /--page must be a positive page number/)
        expect { described_class.new({ page: "first" }).run(set_theory) }
          .to raise_error(Thor::Error, /--page must be a page number or 'all'/)
      end
    end

    it "writes page files and a sha256 manifest into --output-dir" do
      Dir.mktmpdir do |dir|
        out = File.join(dir, "out")
        output = capture_stdout do
          described_class.new(
            { page: "all", format: "dim", output_dir: out },
          ).run(set_theory)
        end
        manifest = JSON.parse(File.read(File.join(out, "manifest.json")))
        entry = manifest.first
        page_bytes = File.binread(File.join(out, entry["path"]))

        aggregate_failures do
          expect(output).to include("wrote 1 page(s); manifest:")
          expect(manifest.length).to eq(1)
          expect(entry.keys).to eq(%w[path sha256 page ordinals])
          expect(entry["path"]).to eq("set_theory_schema_expg1.json")
          expect(entry["page"]).to eq(1)
          expect(entry["ordinals"]).to eq((1..21).map(&:to_s))
          expect(entry["sha256"]).to eq(Digest::SHA256.hexdigest(page_bytes))
          expect(JSON.parse(page_bytes)["graph"]["id"])
            .to eq("schema-set_theory_schema-page-1")
        end
      end
    end

    it "writes the manifest to --manifest or stdout when asked" do
      Dir.mktmpdir do |dir|
        out = File.join(dir, "out")
        manifest_path = File.join(dir, "meta", "manifest.json")
        capture_stdout do
          described_class.new(
            { page: "all", format: "dim", output_dir: out,
              manifest: manifest_path },
          ).run(set_theory)
        end
        expect(File.file?(manifest_path)).to be(true)
        expect(JSON.parse(File.read(manifest_path)).length).to eq(1)

        output = capture_stdout do
          described_class.new(
            { page: "all", format: "dim", output_dir: out, manifest: "-" },
          ).run(set_theory)
        end
        expect(JSON.parse(output).first["path"])
          .to eq("set_theory_schema_expg1.json")
      end
    end

    it "writes a single entity document into --output-dir without a manifest" do
      Dir.mktmpdir do |dir|
        exp = write_two_schema(dir)
        out = File.join(dir, "out")
        output = capture_stdout do
          described_class.new({ output_dir: out }).run(exp)
        end
        aggregate_failures do
          expect(output).to include("wrote 1 file(s) to #{out}")
          expect(File.file?(File.join(out, "schema-alpha.json"))).to be(true)
          expect(File.exist?(File.join(out, "manifest.json"))).to be(false)
        end
      end
    end
  end

  describe "remark plan" do
    it "reports a clear error when the etassia executable is missing" do
      Dir.mktmpdir do |dir|
        exp = File.join(dir, "set_theory_schema.exp")
        FileUtils.cp(fixture_path("set_theory_schema"), exp)
        with_env("EXPRESSIR_ETASSIA_BIN" => "/nonexistent/etassia") do
          capture_stderr do
            expect do
              described_class.new({ remark_plan: true, output_dir: dir }).run(exp)
            end.to raise_error(
              Thor::Error,
              %r{etassia executable not found at /nonexistent/etassia},
            )
          end
        end
      end
    end

    it "validates and renders remark-plan pages without writing in dry-run" do
      Dir.mktmpdir do |dir|
        exp = File.join(dir, "set_theory_schema.exp")
        FileUtils.cp(fixture_path("set_theory_schema"), exp)
        before = Dir.children(dir).sort
        output = begin
          stdout, = capture_streams do
            described_class.new(
              { remark_plan: true, dry_run: true },
            ).run(exp)
          end
          stdout
        rescue Thor::Error => e
          skip "etassia DIM 0.2 renderer not available: #{e.message}" if e.message.include?("etassia")
          raise
        end

        expect(Dir.children(dir).sort).to eq(before)
        entries = JSON.parse(output)
        expect(entries.length).to eq(1)
        entry = entries.first
        expect(entry["path"]).to eq("set_theory_schemaexpg1.svg")
        expect(entry["page"]).to eq(1)
        expect(entry["ordinals"]).to eq((1..21).map(&:to_s))
      end
    end

    it "prints an empty manifest and warns when a schema has no __expressg blocks" do
      Dir.mktmpdir do |dir|
        exp = File.join(dir, "plain.exp")
        File.write(exp, "SCHEMA plain; ENTITY e; END_ENTITY; END_SCHEMA;\n")
        output, stderr = capture_streams do
          described_class.new({ remark_plan: true }).run(exp)
        end
        expect(output).to eq("[]\n")
        expect(stderr).to include("no __expressg remark blocks in schema plain")
      end
    end

    it "writes page SVGs and manifest entries when etassia renders DIM 0.2" do
      Dir.mktmpdir do |dir|
        exp = File.join(dir, "set_theory_schema.exp")
        FileUtils.cp(fixture_path("set_theory_schema"), exp)
        out = File.join(dir, "out")
        begin
          capture_stderr do
            capture_stdout do
              described_class.new(
                { remark_plan: true, output_dir: out },
              ).run(exp)
            end
          end
        rescue Thor::Error => e
          skip "etassia DIM 0.2 renderer not available: #{e.message}" if e.message.include?("etassia")
          raise
        end

        target = File.join(out, "set_theory_schemaexpg1.svg")
        expect(File.file?(target)).to be(true)
        svg = File.binread(target)
        expect(svg).to start_with("<svg")
        manifest = JSON.parse(File.read(File.join(out, "manifest.json")))
        entry = manifest.first
        expect(entry).to eq(
          "path" => "set_theory_schemaexpg1.svg",
          "sha256" => Digest::SHA256.hexdigest(svg),
          "page" => 1,
          "ordinals" => (1..21).map(&:to_s),
        )
      end
    end
  end

  describe "option validation" do
    let(:exp) { fixture_path("set_theory_schema") }

    it "rejects unknown formats and scopes" do
      aggregate_failures do
        expect { described_class.new({ format: "png" }).run(exp) }
          .to raise_error(Thor::Error, /format must be one of: dim, svg/)
        expect { described_class.new({ scope: "module" }).run(exp) }
          .to raise_error(Thor::Error, /scope must be one of: entity, schema/)
      end
    end

    it "rejects conflicting option combinations" do
      aggregate_failures do
        expect { described_class.new({ remark_plan: true, page: "all" }).run(exp) }
          .to raise_error(Thor::Error, /--remark-plan cannot be combined/)
        expect { described_class.new({ remark_plan: true, format: "dim" }).run(exp) }
          .to raise_error(Thor::Error, /--remark-plan emits SVG page files/)
        expect { described_class.new({ dry_run: true }).run(exp) }
          .to raise_error(Thor::Error, /--dry-run requires --remark-plan/)
        expect { described_class.new({ all_pages: true, page: "1" }).run(exp) }
          .to raise_error(Thor::Error, /use either --page or --all-pages/)
        expect do
          described_class.new({ output: "a.json", output_dir: "out" }).run(exp)
        end.to raise_error(Thor::Error, /use either --output or --output-dir/)
        expect { described_class.new({ manifest: "m.json" }).run(exp) }
          .to raise_error(Thor::Error, /--manifest requires --output-dir/)
      end
    end
  end

  describe "etassia SVG rendering (gated on a DIM 0.2 engine)" do
    it "writes the etassia-rendered entity diagram with --format svg" do
      Dir.mktmpdir do |dir|
        exp = write_two_schema(dir)
        out = File.join(dir, "alpha.svg")
        begin
          capture_stdout do
            described_class.new({ format: "svg", output: out }).run(exp)
          end
        rescue Thor::Error => e
          skip "etassia DIM 0.2 renderer not available: #{e.message}" if e.message.include?("etassia")
          raise
        end
        svg = File.read(out)
        expect(svg).to start_with("<svg")
        expect(svg).to include("alpha")
      end
    end
  end

  describe "real iso-10303 sample (read-only)" do
    let(:corpus_exp) do
      root = ENV["ISO_10303_SCHEMAS"] || "/Users/mulgogi/src/mn/iso-10303/schemas"
      File.join(root, "resources/set_theory_schema/set_theory_schema.exp")
    end

    it "emits the corpus page DIM documents without writing to the corpus" do
      skip "iso-10303 sample not available" unless File.file?(corpus_exp)

      pages_output, stderr = capture_streams do
        described_class.new({ page: "all" }).run(corpus_exp)
      end
      documents = JSON.parse(pages_output)
      expect(stderr).to eq("")
      expect(documents.length).to eq(1)
      document = documents.first
      aggregate_failures do
        expect(document["dim"]).to eq("0.2")
        expect(document.dig("graph", "children")
          .filter_map { |node| node.dig("link", "href") }.sort_by(&:to_i))
          .to eq((1..21).map(&:to_s))
        expect(Expressir::Interop::Expressg::Dim.errors(document))
          .to be_empty
      end
    end
  end

  describe "CLI wiring" do
    it "registers export-expressg and hyphenated page options" do
      Dir.mktmpdir do |dir|
        exp = write_two_schema(dir)
        output = capture_stdout do
          Expressir::Cli.start(["export-expressg", exp, "--schema", "beta"])
        end
        expect(JSON.parse(output)["title"]).to include("diagram of beta")

        pages = capture_stdout do
          Expressir::Cli.start(["export-expressg", exp, "--all-pages"])
        end
        expect(JSON.parse(pages)).to be_an(Array)
      end
    end
  end
end
