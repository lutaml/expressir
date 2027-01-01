# frozen_string_literal: true

require "spec_helper"
require "json"
require "tmpdir"

RSpec.describe Expressir::Commands::Slice do
  def fixture_path(relative)
    File.expand_path("../../fixtures/#{relative}", __dir__)
  end

  def example_path
    fixture_path("expressg/j_example1.exp")
  end

  def srl_path
    fixture_path("slice/srl/measure_with_unit_mim.exp")
  end

  def run_cli(*args)
    capture_stdout { Expressir::Cli.start(args) }
  end

  describe "EXPRESS output" do
    it "writes the short-form slice to stdout by default" do
      stdout = run_cli("slice", example_path, "--schema", "top",
                       "--roots", "edge")

      aggregate_failures do
        expect(stdout).to include("SCHEMA top;")
        expect(stdout).to include("point AS node")
        expect(stdout).to include("SCHEMA geom;")
        expect(stdout).not_to include("surface")
      end
    end

    it "accepts comma-separated roots and writes --output" do
      Dir.mktmpdir do |dir|
        output = File.join(dir, "slice.exp")
        stdout, = capture_stdout_and_stderr do
          Expressir::Cli.start(["slice", example_path, "--schema", "top",
                                "--roots", "vertex,face", "--output", output])
        end
        text = File.read(output)

        aggregate_failures do
          expect(stdout).to include("Schema slice written to #{output}")
          expect(text).to include("ENTITY vertex;")
          expect(text).to include("ENTITY face;")
          expect(text).to include("point AS node")
          expect(text).to include("(surface)")
        end
      end
    end

    it "emits a JSON slice document with --format json" do
      stdout = run_cli("slice", example_path, "--schema", "top",
                       "--roots", "vertex", "--format", "json")
      document = JSON.parse(stdout)

      aggregate_failures do
        expect(document["root"]).to eq("top")
        expect(document["schemas"]).to eq(%w[top geom])
        expect(document["roots"]).to eq([
                                          { "schema" => "top", "kind" => "entity",
                                            "id" => "vertex" },
                                        ])
        expect(document["text"]).to include("SCHEMA top;")
        expect(document.dig("manifest", "manifest_version")).to eq(1)
        expect(document.dig("manifest", "stats", "interfaces")).to eq(1)
        expect(document).not_to have_key("dim")
      end
    end
  end

  describe "checker cleanliness" do
    it "produces a multi-schema slice accepted by validate check" do
      Dir.mktmpdir do |dir|
        output = File.join(dir, "slice.exp")
        capture_stdout_and_stderr do
          Expressir::Cli.start(["slice", example_path, "--schema", "top",
                                "--roots", "edge", "--output", output])
          Expressir::Cli.start(["validate", "check", output])
        end
        expect(File.read(output)).to include("SCHEMA geom;")
      end
    end
  end

  describe "metadata" do
    it "writes the JSON dependency manifest" do
      Dir.mktmpdir do |dir|
        output = File.join(dir, "slice.exp")
        manifest_path = File.join(dir, "slice.manifest.json")
        stdout, = capture_stdout_and_stderr do
          Expressir::Cli.start(["slice", srl_path,
                                "--roots", "mim_measure_with_unit_item",
                                "--output", output,
                                "--metadata", manifest_path,
                                "--metadata-format", "json"])
        end
        manifest = JSON.parse(File.read(manifest_path))

        aggregate_failures do
          expect(stdout).to include("Schema slice written to #{output}")
          expect(stdout).to include("Dependency manifest written to #{manifest_path}")
          expect(manifest["root_schema"]).to eq("measure_with_unit_mim")
          expect(manifest["schemas"].map { |s| s["id"] })
            .to eq(%w[measure_with_unit_mim measure_schema measure_with_unit_arm])
          expect(manifest.dig("schemas", 0, "interfaces", 2, "items", 0))
            .to include("name" => "measure", "as" => "resource_measure")
          expect(manifest.dig("stats", "unresolved")).to eq(0)
        end
      end
    end

    it "writes a DIM 0.2 document with --metadata-format dim" do
      Dir.mktmpdir do |dir|
        output = File.join(dir, "slice.exp")
        dim_path = File.join(dir, "slice.dim.json")
        stdout, = capture_stdout_and_stderr do
          Expressir::Cli.start(["slice", example_path, "--schema", "top",
                                "--roots", "edge", "--output", output,
                                "--metadata", dim_path,
                                "--metadata-format", "dim"])
        end
        dim = JSON.parse(File.read(dim_path))

        aggregate_failures do
          expect(stdout).to include("DIM metadata written to #{dim_path}")
          expect(dim["dim"]).to eq("0.2")
          expect(dim["notation"]).to eq("express-g")
          expect(dim.dig("graph", "children").map { |c| c["id"] })
            .to contain_exactly("schema-top", "schema-geom")
          edge = dim.dig("graph", "edges").first
          expect(edge["labels"].map { |l| l["text"] })
            .to eq(["curve", "point > node"])
        end
      end
    end
  end

  describe "selection files and manifests" do
    it "reads roots and schema from a YAML selection spec" do
      Dir.mktmpdir do |dir|
        selection = File.join(dir, "selection.yml")
        File.write(selection, <<~YAML)
          schema: top
          roots:
            entities:
              - face
        YAML
        stdout = run_cli("slice", example_path, "--select", selection)

        aggregate_failures do
          expect(stdout).to include("SCHEMA top;")
          expect(stdout).to include("ENTITY face;")
          expect(stdout).to include("(surface)")
          expect(stdout).not_to include("point AS node")
        end
      end
    end

    it "resolves the closure through an explicit ELF schema manifest" do
      Dir.mktmpdir do |dir|
        manifest = File.join(dir, "schemas.yaml")
        base = fixture_path("slice/srl")
        File.write(manifest, <<~YAML)
          schemas:
            measure_schema:
              path: #{File.join(base, 'measure_schema.exp')}
            measure_with_unit_arm:
              path: #{File.join(base, 'measure_with_unit_arm.exp')}
            measure_with_unit_mim:
              path: #{File.join(base, 'measure_with_unit_mim.exp')}
        YAML
        stdout = run_cli("slice", srl_path,
                         "--manifest", manifest,
                         "--roots", "mim_measure_with_unit_item")

        aggregate_failures do
          expect(stdout).to include("SCHEMA measure_with_unit_mim;")
          expect(stdout).to include("SCHEMA measure_with_unit_arm;")
          expect(stdout).to include("SCHEMA measure_schema;")
          expect(stdout).to include("measure AS resource_measure")
        end
      end
    end
  end

  describe "errors and diagnostics" do
    it "fails clearly on unresolved roots" do
      expect do
        run_cli("slice", example_path, "--schema", "top", "--roots", "nope")
      end.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
        .and output(/unresolved root 'nope'/).to_stderr
    end

    it "fails clearly on cross-schema roots" do
      expect do
        run_cli("slice", example_path, "--schema", "top", "--roots", "geom.point")
      end.to raise_error(SystemExit)
        .and output(/cross-schema root 'geom\.point'/).to_stderr
    end

    it "requires roots or a selection spec" do
      expect do
        run_cli("slice", example_path, "--schema", "top")
      end.to raise_error(SystemExit)
        .and output(/provide --roots/).to_stderr
    end

    it "warns about unresolved references and fails with --strict" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "broken.exp")
        File.write(path, <<~EXPRESS)
          SCHEMA broken;
          ENTITY e;
            x : missing_type;
          END_ENTITY;
          END_SCHEMA;
        EXPRESS
        stdout, stderr = capture_stdout_and_stderr do
          Expressir::Cli.start(["slice", path, "--roots", "e"])
        end
        aggregate_failures do
          expect(stdout).to include("ENTITY e;")
          expect(stderr).to include("unresolved type reference 'missing_type'")
        end

        expect do
          Expressir::Cli.start(["slice", path, "--roots", "e", "--strict"])
        end.to raise_error(SystemExit)
          .and output(/has 1 unresolved reference/).to_stderr
      end
    end
  end

  def capture_stdout_and_stderr(&block)
    stdout = nil
    stderr = capture_stderr do
      stdout = capture_stdout(&block)
    end
    [stdout, stderr]
  end
end
