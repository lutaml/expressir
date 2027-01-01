# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "tmpdir"
require "fileutils"
require "json"

RSpec.describe Expressir::Commands::Dot do
  let(:schemas) { OracleHelper.eengine_fixture("schemas") }
  let(:goldens) { OracleHelper.eengine_fixture("golden") }
  let(:root_arm) { File.join(schemas, "stepmod", "data", "modules", "root", "arm.exp") }
  let(:stepmod) { File.join(schemas, "stepmod") }
  let(:small) { File.join(schemas, "small.exp") }

  def capture_stdout
    original = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = original
  end

  def run_dot(options, *paths)
    capture_stdout { described_class.new(options).run(*paths) }
  end

  def golden_body(name)
    OracleHelper.dot_body(File.read(File.join(goldens, name)))
  end

  describe "interface graph" do
    it "matches the committed eengine interface goldens and option variants" do
      variants = {
        "root_arm-interface.dot" => {},
        "root_arm-interface-use.dot" => { iface: "use" },
        "root_arm-interface-ref.dot" => { iface: "ref" },
        "root_arm-interface-depth1.dot" => { depth: 1 },
        "root_arm-interface-prune.dot" => { prune: "leaf" },
      }
      aggregate_failures do
        variants.each do |name, options|
          text = run_dot(options.merge(stepmod: stepmod), root_arm)
          expect(OracleHelper.dot_body(text)).to eq(golden_body(name)), name
        end
      end
    end

    it "accepts interface colors" do
      text = run_dot({ stepmod: stepmod, uf_color: "red", rf_color: "orange" },
                     root_arm)
      aggregate_failures do
        expect(text).to include("edge [color=red];")
        expect(text).to include("edge [color=orange];")
      end
    end

    it "emits the eengine degenerate empty graph for a schema without interfaces" do
      text = run_dot({}, small)
      expected = <<~DOT
        digraph interfaces {
          node [shape=none];
          edge [color=blue];
          edge [color=green];
        }
      DOT
      expect(OracleHelper.dot_body(text)).to eq(OracleHelper.dot_body(expected))
    end
  end

  describe "path graph" do
    it "matches the committed eengine path goldens" do
      requests = {
        "base-path.dot" => %w[base child],
        "child-path.dot" => %w[child base],
        "holder-path.dot" => %w[holder base],
      }
      aggregate_failures do
        requests.each do |name, entities|
          text = run_dot({ graph: "path", entity: entities.join(",") }, small)
          expect(OracleHelper.dot_body(text)).to eq(golden_body(name)), name
        end
      end
    end

    it "applies path edge and node colors" do
      Dir.mktmpdir("dot-colors-") do |dir|
        path = File.join(dir, "chain.exp")
        File.write(path, <<~EXP)
          SCHEMA chain;
          ENTITY part;
            id : STRING;
          END_ENTITY;
          ENTITY super_part
            SUBTYPE OF (part);
          END_ENTITY;
          TYPE shape = SELECT (part); END_TYPE;
          ENTITY shaped;
            form : shape;
          END_ENTITY;
          END_SCHEMA;
        EXP
        options = { graph: "path", sub_color: "red", super_color: "blue",
                    attribute_color: "green", select_color: "yellow" }
        sub = run_dot(options.merge(entity: "part,super_part"), path)
        sup = run_dot(options.merge(entity: "super_part,part"), path)
        select = run_dot(options.merge(entity: "shaped,part"), path)
        attr = run_dot({ graph: "path", entity: "base,child",
                         attribute_color: "green" }, small)
        aggregate_failures do
          expect(sub).to include('part -> super_part [label="sub",color=red];')
          expect(sup).to include('super_part -> part [label="super",color=blue];')
          expect(select).to include('shaped -> shape [label="form",color=green];')
          expect(select).to include("shape [shape=oval,color=yellow];")
          expect(attr).to include('child -> base [label="parts[i]",color=green];')
        end
      end
    end

    it "writes a valid single-node graph for one entity" do
      text = run_dot({ graph: "path", entity: "base" }, small)
      aggregate_failures do
        expect(text).to include("digraph base_path {")
        expect(text).to include("base [shape=box,style=rounded];")
      end
    end
  end

  describe "supertype graph" do
    it "matches the committed eengine supertype goldens" do
      {
        "child" => "child-supertype.json",
        "base" => "base-supertype.json",
      }.each do |entity, golden|
        text = run_dot({ graph: "supertype", entity: entity }, small)
        expected = JSON.parse(File.read(File.join(goldens, golden)))
        expect(OracleHelper.supertype_graph(text)).to eq(expected), entity
      end
    end
  end

  describe "schema graph" do
    it "writes the per-schema declaration inventory" do
      text = run_dot({ graph: "schema" }, small)
      aggregate_failures do
        expect(text).to include("digraph small {")
        expect(text).to include("// Entities:           5")
        expect(text).to include("e_base [label=\"base\"]")
        expect(text).to include("e_base -> e_child;")
      end
    end

    it "handles an empty schema" do
      Dir.mktmpdir("dot-empty-") do |dir|
        path = File.join(dir, "empty.exp")
        File.write(path, "SCHEMA empty;\nEND_SCHEMA;\n")
        text = run_dot({ graph: "schema" }, path)
        aggregate_failures do
          expect(text).to include("digraph empty {")
          expect(text).to include("// Entities:           0")
          expect(text).to include("// Constants:          0")
        end
      end
    end
  end

  describe "population (data) graph" do
    let(:population) { File.join(schemas, "population.p21") }
    let(:validate_schema) { File.join(schemas, "validate_schema.exp") }

    it "draws the population graph under the population file name" do
      text = run_dot({ graph: "data", population: population }, validate_schema)
      aggregate_failures do
        expect(text).to include("digraph population {")
        expect(text).to include("e_point [label=\"POINT\",shape=ellipse,color=red];")
        expect(text).to include("i1 [label=\"#1\",shape=box,color=magenta];")
        expect(text).to include("i3 -> i1 [arrowhead=dot,color=blue];")
      end
    end

    it "accepts population as an alias for data" do
      data = run_dot({ graph: "data", population: population }, validate_schema)
      alias_text = run_dot({ graph: "population", population: population },
                           validate_schema)
      expect(alias_text).to eq(data)
    end

    it "writes an empty graph for an empty population" do
      Dir.mktmpdir("dot-pop-") do |dir|
        path = File.join(dir, "empty.p21")
        File.write(path, <<~P21)
          ISO-10303-21;
          HEADER;
          FILE_SCHEMA(('VALIDATE_SCHEMA'));
          ENDSEC;
          DATA;
          ENDSEC;
          END-ISO-10303-21;
        P21
        text = run_dot({ graph: "data", population: path }, validate_schema)
        aggregate_failures do
          expect(text).to include("digraph empty {")
          expect(text).not_to include("e_point")
          expect(text).not_to include("i1 ")
        end
      end
    end
  end

  describe "output and shared options" do
    it "writes to --output and reports the path" do
      Dir.mktmpdir("dot-out-") do |dir|
        output = File.join(dir, "small.dot")
        message = run_dot({ graph: "schema", output: output }, small)
        aggregate_failures do
          expect(message).to include("written to #{output}")
          expect(File.read(output)).to include("digraph small {")
        end
      end
    end

    it "resolves the closure through a schema manifest" do
      Dir.mktmpdir("dot-manifest-") do |dir|
        dep_dir = File.join(dir, "elsewhere")
        FileUtils.mkdir_p(dep_dir)
        dep = File.join(dep_dir, "dep_file.exp")
        File.write(dep, "SCHEMA dep;\nTYPE label = STRING; END_TYPE;\nEND_SCHEMA;\n")
        root = File.join(dir, "root.exp")
        File.write(root, <<~EXP)
          SCHEMA root;
          USE FROM dep (label);
          ENTITY e;
            x : label;
          END_ENTITY;
          END_SCHEMA;
        EXP
        manifest = File.join(dir, "manifest.yaml")
        File.write(manifest, <<~YAML)
          ---
          schemas:
            dep:
              path: #{dep}
        YAML
        text = run_dot({ manifest: manifest }, root)
        expect(text).to include("root -> dep [arrowhead=curve];")
      end
    end

    it "selects a schema from a multi-schema file with --schema" do
      Dir.mktmpdir("dot-select-") do |dir|
        path = File.join(dir, "concat.exp")
        File.write(path, <<~EXP)
          SCHEMA alpha;
          ENTITY a; x : STRING; END_ENTITY;
          END_SCHEMA;
          SCHEMA beta;
          USE FROM alpha;
          ENTITY b; y : STRING; END_ENTITY;
          END_SCHEMA;
        EXP
        text = run_dot({ graph: "interface", schema: "beta" }, path)
        aggregate_failures do
          expect(text).to include("beta -> alpha [arrowhead=normal];")
          expect { described_class.new({}).run(path) }
            .to raise_error(Thor::Error, /declares 2 schemas.*--schema/)
          expect { described_class.new({ schema: "nope" }).run(path) }
            .to raise_error(Thor::Error, /no schema 'nope'/)
        end
      end
    end

    it "validates the dialect option" do
      expect { run_dot({ dialect: "10303-11:2004" }, small) }
        .not_to raise_error
      expect { described_class.new({ dialect: "bogus" }).run(small) }
        .to raise_error(Thor::Error, /dialect/)
    end
  end

  describe "missing inputs and invalid options" do
    it "reports a missing schema file" do
      expect { described_class.new({}).run("/nonexistent/schema.exp") }
        .to raise_error(Thor::Error, /file not found: \/nonexistent\/schema.exp/)
    end

    it "raises for invalid graph and option values" do
      aggregate_failures do
        expect { described_class.new({ graph: "nonsense" }).run(small) }
          .to raise_error(Thor::Error, /graph must be one of/)
        expect { described_class.new({ graph: "path" }).run(small) }
          .to raise_error(Thor::Error, /--entity/)
        expect { described_class.new({ graph: "supertype" }).run(small) }
          .to raise_error(Thor::Error, /--entity/)
        expect { described_class.new({ iface: "bogus" }).run(small) }
          .to raise_error(Thor::Error, /iface must be one of/)
        expect { described_class.new({ uf_color: "pink" }).run(small) }
          .to raise_error(Thor::Error, /uf_color must be one of/)
        expect { described_class.new({ depth: 0 }).run(small) }
          .to raise_error(Thor::Error, /depth must be a positive integer/)
      end
    end

    it "raises for unknown entities on path and supertype graphs" do
      aggregate_failures do
        expect do
          described_class.new({ graph: "path", entity: "nope,base" }).run(small)
        end.to raise_error(Thor::Error, /declaration\(s\) not found.*nope/)
        expect do
          described_class.new({ graph: "supertype", entity: "nope" }).run(small)
        end.to raise_error(Thor::Error, /entity 'nope' not found/)
      end
    end

    it "requires a population file for the data graph" do
      aggregate_failures do
        expect { described_class.new({ graph: "data" }).run(small) }
          .to raise_error(Thor::Error, /--population/)
        expect do
          described_class.new({ graph: "data", population: "/nope.p21" }).run(small)
        end.to raise_error(Thor::Error, /population file not found/)
        expect do
          described_class.new({ graph: "path", entity: "base,child",
                                population: "x.p21" }).run(small)
        end.to raise_error(Thor::Error, /--population is only valid/)
      end
    end
  end

  describe "CLI integration" do
    it "runs through the Thor command surface" do
      out = capture_stdout do
        Expressir::Cli.start(["dot", small, "--graph", "schema"])
      end
      expect(out).to include("digraph small {")
    end
  end
end
