# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "tmpdir"
require "fileutils"
require "json"

RSpec.describe Expressir::Commands::Xref do
  let(:schemas) { OracleHelper.eengine_fixture("schemas") }
  let(:validate_schema) { File.join(schemas, "validate_schema.exp") }
  let(:population) { File.join(schemas, "population.p21") }
  let(:stepmod) { File.join(schemas, "stepmod") }
  let(:root_arm) do
    File.join(schemas, "stepmod", "data", "modules", "root", "arm.exp")
  end
  let(:eengine_report) do
    <<~REPORT
      /* Schemata: VALIDATE_SCHEMA */

      /* ================================================== */

      --------------------------------------------------
      #1=POINT
          POINT.x: 1.0
          POINT.y: 2.0
        refs: #3<LINE>
      --------------------------------------------------
      #2=POINT
          POINT.x: 3.0
          POINT.y: 4.0
        refs: #3<LINE>
      --------------------------------------------------
      #3=LINE
          LINE.start_point: #1<POINT>
          LINE.end_point: #2<POINT>
        refs: <<None>>
    REPORT
  end
  let(:human_report) do
    <<~REPORT
      Schemata: VALIDATE_SCHEMA
      Instances: 3

      #1=POINT
        POINT.x: 1.0
        POINT.y: 2.0
        refs: #3<LINE>

      #2=POINT
        POINT.x: 3.0
        POINT.y: 4.0
        refs: #3<LINE>

      #3=LINE
        LINE.start_point: #1<POINT>
        LINE.end_point: #2<POINT>
        refs: none
    REPORT
  end

  def capture_stdout
    original = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = original
  end

  def run_xref(options, *paths)
    capture_stdout { described_class.new(options).run(*paths) }
  end

  describe "eengine report format" do
    it "emits the eengine report body by default" do
      expect(run_xref({}, validate_schema, population))
        .to eq(eengine_report)
    end

    it "accepts an explicit --format eengine" do
      expect(run_xref({ format: "eengine" }, validate_schema, population))
        .to eq(eengine_report)
    end
  end

  describe "human report format" do
    it "emits the readable summary for --format human and its text alias" do
      human = run_xref({ format: "human" }, validate_schema, population)
      text = run_xref({ format: "text" }, validate_schema, population)
      aggregate_failures do
        expect(human).to eq(human_report)
        expect(text).to eq(human)
      end
    end

    it "renders complex instances and inherited attributes" do
      Dir.mktmpdir("xref-human-") do |dir|
        schema, pop = write_demo_fixture(dir)
        text = run_xref({ format: "human" }, schema, pop)
        aggregate_failures do
          expect(text).to include("#4=(BASE+PRODUCT)")
          expect(text).to include("  -- BASE\n  BASE.id: 'bb'")
          expect(text).to include("  -- PRODUCT\n  BASE.id: 'pp'\n  PRODUCT.note: 'nn'")
          expect(text).to include("refs: #3<HOLDER>")
          expect(text).to include("refs: none")
        end
      end
    end
  end

  describe "json report format" do
    it "emits the structured report data" do
      json = JSON.parse(run_xref({ format: "json" }, validate_schema, population))
      instances = json["sections"].first["instances"]
      aggregate_failures do
        expect(json["schemata"]).to eq(["VALIDATE_SCHEMA"])
        expect(json["sections"].first["name"]).to be_nil
        expect(instances.map { |entry| entry["id"] }).to eq(%w[#1 #2 #3])
        expect(instances[0]["parts"].first["attributes"]).to eq(
          [
            { "owner" => "POINT", "name" => "x", "value" => "1.0" },
            { "owner" => "POINT", "name" => "y", "value" => "2.0" },
          ],
        )
        expect(instances[0]["refs"]).to eq([{ "id" => "#3", "entity" => "LINE" }])
        expect(instances[2]["refs"]).to eq([])
      end
    end

    it "captures complex parts and inherited attribute owners" do
      Dir.mktmpdir("xref-json-") do |dir|
        schema, pop = write_demo_fixture(dir)
        json = JSON.parse(run_xref({ format: "json" }, schema, pop))
        instances = json["sections"].first["instances"]
        product = instances.find { |entry| entry["id"] == "#2" }
        complex = instances.find { |entry| entry["id"] == "#4" }
        aggregate_failures do
          expect(product["parts"].first["attributes"].map { |a| a["owner"] })
            .to eq(%w[BASE PRODUCT])
          expect(complex["complex"]).to be(true)
          expect(complex["entity"]).to eq("BASE+PRODUCT")
          expect(complex["parts"].map { |part| part["entity"] })
            .to eq(%w[BASE PRODUCT])
          expect(complex["refs"]).to eq([])
        end
      end
    end

    it "handles an empty population" do
      Dir.mktmpdir("xref-empty-") do |dir|
        pop = File.join(dir, "empty.p21")
        File.write(pop, <<~P21)
          ISO-10303-21;
          HEADER;
          FILE_SCHEMA(('VALIDATE_SCHEMA'));
          ENDSEC;
          DATA;
          ENDSEC;
          END-ISO-10303-21;
        P21
        eengine = run_xref({}, validate_schema, pop)
        human = run_xref({ format: "human" }, validate_schema, pop)
        json = JSON.parse(run_xref({ format: "json" }, validate_schema, pop))
        aggregate_failures do
          expect(eengine).to eq(<<~REPORT)
            /* Schemata: VALIDATE_SCHEMA */

            /* ================================================== */

          REPORT
          expect(human).to eq("Schemata: VALIDATE_SCHEMA\nInstances: 0\n\n")
          expect(json["sections"].first["instances"]).to eq([])
        end
      end
    end
  end

  describe "schema closure and shared options" do
    it "resolves the interface closure with --stepmod" do
      Dir.mktmpdir("xref-stepmod-") do |dir|
        pop = File.join(dir, "pop.p21")
        File.write(pop, <<~P21)
          ISO-10303-21;
          HEADER;
          FILE_SCHEMA(('ROOT_ARM'));
          ENDSEC;
          DATA;
          #1=MID_THING('abc');
          #2=ROOT_THING(#1);
          ENDSEC;
          END-ISO-10303-21;
        P21
        report = run_xref({ stepmod: stepmod }, root_arm, pop)
        aggregate_failures do
          expect(report).to include("/* Schemata: ROOT_ARM,MID_ARM,LEAF */")
          expect(report).to include("MID_THING.name: 'abc'")
          expect(report).to include("ROOT_THING.child: #1<MID_THING>")
        end
      end
    end

    it "raises with a resolver hint when interfaces cannot be resolved" do
      Dir.mktmpdir("xref-noclosure-") do |dir|
        schema = File.join(dir, "root.exp")
        File.write(schema, "SCHEMA root;\nUSE FROM missing_dep;\nEND_SCHEMA;\n")
        pop = File.join(dir, "pop.p21")
        File.write(pop, <<~P21)
          ISO-10303-21;
          HEADER;
          FILE_SCHEMA(('ROOT'));
          ENDSEC;
          DATA;
          ENDSEC;
          END-ISO-10303-21;
        P21
        expect { described_class.new({}).run(schema, pop) }
          .to raise_error(Thor::Error,
                          /schema\(s\) not found: missing_dep.*--manifest/)
      end
    end

    it "resolves the closure through a schema manifest" do
      Dir.mktmpdir("xref-manifest-") do |dir|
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
        pop = File.join(dir, "pop.p21")
        File.write(pop, <<~P21)
          ISO-10303-21;
          HEADER;
          FILE_SCHEMA(('ROOT'));
          ENDSEC;
          DATA;
          #1=E('v');
          ENDSEC;
          END-ISO-10303-21;
        P21
        manifest = File.join(dir, "manifest.yaml")
        File.write(manifest, <<~YAML)
          ---
          schemas:
            dep:
              path: #{dep}
        YAML
        report = run_xref({ manifest: manifest }, root, pop)
        expect(report).to include("/* Schemata: ROOT,DEP */")
      end
    end

    it "validates the dialect option" do
      aggregate_failures do
        expect { run_xref({ dialect: "10303-11:2004" }, validate_schema, population) }
          .not_to raise_error
        expect do
          described_class.new({ dialect: "bogus" }).run(validate_schema, population)
        end.to raise_error(Thor::Error, /dialect/)
      end
    end

    it "writes to --output and reports the path" do
      Dir.mktmpdir("xref-out-") do |dir|
        output = File.join(dir, "report.xref")
        message = run_xref({ output: output }, validate_schema, population)
        aggregate_failures do
          expect(message).to include("written to #{output}")
          expect(File.read(output)).to eq(eengine_report)
        end
      end
    end
  end

  describe "missing inputs and errors" do
    it "reports missing schema and population files" do
      aggregate_failures do
        expect do
          described_class.new({}).run("/nonexistent/schema.exp", population)
        end.to raise_error(Thor::Error, /schema file not found/)
        expect do
          described_class.new({}).run(validate_schema, "/nonexistent/pop.p21")
        end.to raise_error(Thor::Error, /population file not found/)
      end
    end

    it "reports unknown formats and invalid populations" do
      Dir.mktmpdir("xref-bad-") do |dir|
        bad = File.join(dir, "bad.p21")
        File.write(bad, "not a p21 file")
        aggregate_failures do
          expect do
            described_class.new({ format: "yaml" }).run(validate_schema, population)
          end.to raise_error(Thor::Error, /format must be one of/)
          expect do
            described_class.new({}).run(validate_schema, bad)
          end.to raise_error(Thor::Error, /xref failed/)
        end
      end
    end

    it "reports a schema file without a schema declaration" do
      Dir.mktmpdir("xref-noschema-") do |dir|
        empty = File.join(dir, "empty.exp")
        File.write(empty, "-- only a remark\n")
        expect { described_class.new({}).run(empty, population) }
          .to raise_error(Thor::Error, /no schema in/)
      end
    end
  end

  describe "CLI integration" do
    it "runs through the Thor command surface" do
      out = capture_stdout do
        Expressir::Cli.start(["xref", validate_schema, population])
      end
      expect(out).to eq(eengine_report)
    end
  end

  def write_demo_fixture(dir)
    schema = File.join(dir, "demo.exp")
    File.write(schema, <<~EXP)
      SCHEMA xref_demo;
        ENTITY base;
          id : STRING;
        END_ENTITY;
        ENTITY product
          SUBTYPE OF (base);
          note : STRING;
        END_ENTITY;
        ENTITY holder;
          part : product;
        END_ENTITY;
      END_SCHEMA;
    EXP
    pop = File.join(dir, "demo.p21")
    File.write(pop, <<~P21)
      ISO-10303-21;
      HEADER;
      FILE_SCHEMA(('XREF_DEMO'));
      ENDSEC;
      DATA;
      #1=BASE('b1');
      #2=PRODUCT('p1','note');
      #3=HOLDER(#2);
      #4=(BASE('bb') PRODUCT('pp','nn'));
      ENDSEC;
      END-ISO-10303-21;
    P21
    [schema, pop]
  end
end
