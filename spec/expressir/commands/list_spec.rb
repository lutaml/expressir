# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "tmpdir"
require "fileutils"

RSpec.describe Expressir::Commands::List do
  let(:fixtures) { File.join(Expressir.root.to_s, "spec", "fixtures") }
  let(:schemas) { OracleHelper.eengine_fixture("schemas") }
  let(:small) { File.join(schemas, "small.exp") }
  let(:empty_schema) { File.join(fixtures, "empty_schema.exp") }
  let(:stepmod) { File.join(schemas, "stepmod") }
  let(:root_arm) do
    File.join(schemas, "stepmod", "data", "modules", "root", "arm.exp")
  end
  let(:closure_listing) do
    <<~LISTING
      SCHEMA leaf;

      (* TYPE                   1 *)
      (* ENTITY                 1 *)
      (* FUNCTION               0 *)
      (* PROCEDURE              0 *)
      (* RULE                   0 *)
      (* SUBTYPE_CONSTRAINT     0 *)

        TYPE LEAF.label;
        ENTITY LEAF.node;
      SCHEMA mid_arm;

      (* TYPE                   0 *)
      (* ENTITY                 1 *)
      (* FUNCTION               0 *)
      (* PROCEDURE              0 *)
      (* RULE                   0 *)
      (* SUBTYPE_CONSTRAINT     0 *)

          USE FROM leaf(...);
        ENTITY MID_ARM.mid_thing;
      SCHEMA root_arm;

      (* TYPE                   0 *)
      (* ENTITY                 1 *)
      (* FUNCTION               0 *)
      (* PROCEDURE              0 *)
      (* RULE                   0 *)
      (* SUBTYPE_CONSTRAINT     0 *)

          USE FROM Mid_arm;
          REFERENCE FROM leaf(...);
        ENTITY ROOT_ARM.root_thing;
    LISTING
  end

  def capture_stdout
    original = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = original
  end

  def run_list(options, path)
    capture_stdout { described_class.new(options).run(path) }
  end

  def eengine_fixture_body(name)
    File.read(File.join(fixtures, "#{name}-list.txt")).lines
      .drop_while { |line| !line.start_with?("SCHEMA ") }.join
  end

  describe "text listing" do
    it "matches the committed eengine list bodies" do
      [
        %w[empty_schema empty_schema],
        ["examples/nested_functions_test_schema",
         "examples/nested_functions_test_schema"],
      ].each do |schema_name, fixture_name|
        path = File.join(fixtures, "#{schema_name}.exp")
        text = run_list({}, path)
        expect(text).to eq(eengine_fixture_body(fixture_name))
      end
    end

    it "lists the interface closure with title-cased arm targets" do
      text = run_list({ stepmod: stepmod }, root_arm)
      expect(text).to eq(closure_listing.chomp)
    end

    it "resolves the closure through a schema manifest" do
      Dir.mktmpdir("list-manifest-") do |dir|
        dep_dir = File.join(dir, "elsewhere")
        FileUtils.mkdir_p(dep_dir)
        dep = File.join(dep_dir, "dep_file.exp")
        File.write(dep, "SCHEMA m_arm;\nTYPE label = STRING; END_TYPE;\nEND_SCHEMA;\n")
        root = File.join(dir, "root.exp")
        File.write(root, <<~EXP)
          SCHEMA m_mim;
          USE FROM m_arm (label);
          ENTITY e;
            x : label;
          END_ENTITY;
          END_SCHEMA;
        EXP
        manifest = File.join(dir, "manifest.yaml")
        File.write(manifest, <<~YAML)
          ---
          schemas:
            m_arm:
              path: #{dep}
        YAML
        text = run_list({ manifest: manifest }, root)
        aggregate_failures do
          expect(text).to include("SCHEMA m_arm;")
          expect(text).to include("SCHEMA m_mim;")
          expect(text).to include("USE FROM M_arm(...);")
          expect(text).to include("ENTITY M_MIM.e;")
        end
      end
    end

    it "filters to one schema with --schema" do
      Dir.mktmpdir("list-select-") do |dir|
        path = File.join(dir, "concat.exp")
        File.write(path, <<~EXP)
          SCHEMA alpha;
          ENTITY a; x : STRING; END_ENTITY;
          END_SCHEMA;
          SCHEMA beta;
          ENTITY b; y : STRING; END_ENTITY;
          END_SCHEMA;
        EXP
        all = run_list({}, path)
        only = run_list({ schema: "beta" }, path)
        aggregate_failures do
          expect(all).to include("SCHEMA alpha;")
          expect(all).to include("SCHEMA beta;")
          expect(only).to include("SCHEMA beta;")
          expect(only).not_to include("SCHEMA alpha;")
          expect { described_class.new({ schema: "nope" }).run(path) }
            .to raise_error(Thor::Error, /no schema 'nope'/)
        end
      end
    end
  end

  describe "XML output" do
    it "emits the SMRL index XML with resource casing by default" do
      text = run_list({ xml_output: true }, small)
      aggregate_failures do
        expect(text).to start_with("<!-- Written by Expressir -->")
        expect(text).to include("<!-- File: #{small} -->")
        expect(text).to include("<concatenated_express_file_content_list>")
        expect(text).to include("<schema>small</schema>")
        expect(text).to include("<!-- TYPE                   3 -->")
        expect(text).to include("<entity>small.base</entity>")
        expect(text).to include("<type>small.colour</type>")
        expect(text).to include("<constant>min_weight</constant>")
        expect(text).to include("</concatenated_express_file_content_list>")
      end
    end

    it "applies eengine ARM entity casing with --mode arm_longform" do
      text = run_list({ xml_output: true, mode: "arm_longform" }, small)
      aggregate_failures do
        expect(text).to include("<entity>small.Base</entity>")
        expect(text).to include("<entity>small.Child</entity>")
      end
    end

    it "keeps entity names downcased for mim modes" do
      text = run_list({ xml_output: true, mode: "mim_longform" }, small)
      aggregate_failures do
        expect(text).to include("<entity>small.base</entity>")
        expect(text).not_to include("<entity>small.Base</entity>")
      end
    end

    it "emits the closure XML with arm schema name casing" do
      text = run_list({ xml_output: true, mode: "arm_longform",
                        stepmod: stepmod }, root_arm)
      aggregate_failures do
        expect(text).to include("<schema>Mid_arm</schema>")
        expect(text).to include("<schema>Root_arm</schema>")
        expect(text).to include("<use-from>Mid_arm</use-from>")
        expect(text).to include("<use-from>leaf(...)</use-from>")
        expect(text).to include("<reference-from>leaf(...)</reference-from>")
        expect(text).to include("<entity>Mid_arm.Mid_thing</entity>")
        expect(text).to include("<entity>Root_arm.Root_thing</entity>")
      end
    end

    it "emits the empty schema with zero counts" do
      text = run_list({ xml_output: true }, empty_schema)
      aggregate_failures do
        expect(text).to include("<schema>empty_schema</schema>")
        expect(text).to include("<!-- TYPE                   0 -->")
        expect(text).to include("<!-- SUBTYPE_CONSTRAINT     0 -->")
        expect(text).not_to include("<type>")
      end
    end
  end

  describe "output and shared options" do
    it "writes to --output and reports the path" do
      Dir.mktmpdir("list-out-") do |dir|
        output = File.join(dir, "small-list.txt")
        message = run_list({ output: output }, small)
        aggregate_failures do
          expect(message).to include("written to #{output}")
          expect(File.read(output)).to include("SCHEMA small;")
        end
      end
    end

    it "validates the dialect and mode options" do
      aggregate_failures do
        expect { run_list({ dialect: "10303-11:2004" }, small) }
          .not_to raise_error
        expect { described_class.new({ dialect: "bogus" }).run(small) }
          .to raise_error(Thor::Error, /dialect/)
        expect { described_class.new({ mode: "bogus" }).run(small) }
          .to raise_error(Thor::Error, /mode must be one of/)
      end
    end
  end

  describe "missing inputs and errors" do
    it "reports a missing file" do
      expect { described_class.new({}).run("/nonexistent/schema.exp") }
        .to raise_error(Thor::Error, /file not found/)
    end

    it "reports a file without a schema declaration" do
      Dir.mktmpdir("list-noschema-") do |dir|
        path = File.join(dir, "empty.exp")
        File.write(path, "-- only a remark\n")
        expect { described_class.new({}).run(path) }
          .to raise_error(Thor::Error, /no schema in/)
      end
    end

    it "reports a schema that fails to parse" do
      Dir.mktmpdir("list-bad-") do |dir|
        path = File.join(dir, "bad.exp")
        File.write(path, "SCHEMA bad;\nENTITY ;;;\nEND_SCHEMA;\n")
        expect { described_class.new({}).run(path) }
          .to raise_error(Thor::Error, /failed to parse/)
      end
    end
  end

  describe "CLI integration" do
    it "runs through the Thor command surface" do
      out = capture_stdout do
        Expressir::Cli.start(["list", small])
      end
      expect(out).to include("SCHEMA small;")
    end
  end
end
