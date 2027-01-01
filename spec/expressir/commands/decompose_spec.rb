# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"

RSpec.describe "expressir decompose" do # rubocop:disable RSpec/DescribeClass
  let(:tmpdir) { Dir.mktmpdir("decompose-cli-") }
  let(:longform_src) do
    <<~EXP
      SCHEMA root_lf;

      CONSTANT
        max_len : INTEGER := 10;
      END_CONSTANT;

      TYPE label = STRING;
      END_TYPE;

      ENTITY base_thing;
        x : INTEGER;
      END_ENTITY;

      ENTITY child
        SUBTYPE OF (base_thing);
        name : label;
      END_ENTITY;

      FUNCTION helper(n : INTEGER) : INTEGER;
        RETURN (n + 1);
      END_FUNCTION;

      RULE r FOR (child);
      WHERE
        ok: helper(1) > 0;
      END_RULE;

      END_SCHEMA;
    EXP
  end
  let(:longform_path) { write_file("root_lf.exp", longform_src) }

  after { FileUtils.remove_entry(tmpdir) }

  def write_file(name, content)
    path = File.join(tmpdir, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def run_cli(args)
    original_stdout = $stdout
    original_stderr = $stderr
    $stdout = StringIO.new
    $stderr = StringIO.new
    code = 0
    begin
      Expressir::Cli.start(args)
    rescue SystemExit => e
      code = e.status
    ensure
      out = $stdout.string
      err = $stderr.string
      $stdout = original_stdout
      $stderr = original_stderr
    end
    [out, err, code]
  end

  it "decomposes to a multi-schema document on stdout by default" do
    out, _err, code = run_cli(["decompose", longform_path])

    aggregate_failures do
      expect(code).to eq(0)
      expect(out).to include("SCHEMA root_lf;")
      expect(out).to include("CONSTANT")
      expect(out).to include("FUNCTION helper")
      reparsed = Expressir::Express::Parser.from_exp(
        out, skip_references: true
      )
      expect(reparsed.schemas.map(&:id)).to include("root_lf")
    end
  end

  it "applies a YAML plan and writes the result to --output" do
    plan = write_file("plan.yaml", <<~YAML)
      root:
        - child
        - r
        - max_len
      support_x:
        - base_thing
        - label
        - helper
    YAML
    output = File.join(tmpdir, "decomposed.exp")
    out, _err, code = run_cli(
      ["decompose", longform_path, "--plan", plan, "--output", output],
    )
    text = File.read(output)

    aggregate_failures do
      expect(code).to eq(0)
      expect(out).to include(output)
      expect(text).to include("SCHEMA root;")
      expect(text).to include("SCHEMA support_x;")
      expect(text).to include("USE FROM support_x")
      expect(text).to include("REFERENCE FROM support_x")
      expect(text).to include("ENTITY child")
      expect(text).to include("ENTITY base_thing")
      reparsed = Expressir::Express::Parser.from_exp(
        text, skip_references: true
      )
      expect(reparsed.schemas.map(&:id)).to eq(%w[root support_x])
    end
  end

  it "accepts a JSON plan" do
    plan = write_file(
      "plan.json",
      JSON.generate(
        "root" => ["child"],
        "support_x" => %w[base_thing label max_len helper r],
      ),
    )
    out, _err, code = run_cli(["decompose", longform_path, "--plan", plan])
    aggregate_failures do
      expect(code).to eq(0)
      expect(out).to include("SCHEMA root;")
      expect(out).to include("SCHEMA support_x;")
    end
  end

  it "writes one file per schema with --output-dir" do
    plan = write_file("plan.yaml", <<~YAML)
      root: [child, r]
      support_x: [base_thing, label, max_len, helper]
    YAML
    dir = File.join(tmpdir, "out")
    out, _err, code = run_cli(
      ["decompose", longform_path, "--plan", plan, "--output-dir", dir],
    )

    aggregate_failures do
      expect(code).to eq(0)
      expect(Dir.children(dir).sort).to eq(%w[root.exp support_x.exp])
      expect(File.read(File.join(dir, "root.exp"))).to include("SCHEMA root;")
      expect(File.read(File.join(dir, "support_x.exp")))
        .to include("SCHEMA support_x;")
      expect(out).to include("Decomposed into 2 schema(s)")
    end
  end

  it "names the root schema with --root-name" do
    plan = write_file("plan.yaml", "types: [label]\n")
    out, _err, code = run_cli(
      ["decompose", longform_path, "--plan", plan, "--root-name", "base_root"],
    )
    aggregate_failures do
      expect(code).to eq(0)
      expect(out).to include("SCHEMA base_root;")
      expect(out).to include("SCHEMA types;")
      reparsed = Expressir::Express::Parser.from_exp(
        out, skip_references: true
      )
      expect(reparsed.schemas.map(&:id)).to contain_exactly("base_root", "types")
      root_schema = reparsed.schemas.find { |schema| schema.id == "base_root" }
      expect(root_schema.entities.map(&:id)).to include("child", "base_thing")
      expect(root_schema.functions.map(&:id)).to eq(["helper"])
    end
  end

  describe "name-clash recovery" do
    let(:clash_longform) do
      write_file("main_lf.exp", <<~EXP)
        SCHEMA main_lf;

        ENTITY farming_dot_dog;
          name : STRING;
        END_ENTITY;

        ENTITY herder;
          dogs : SET OF farming_dot_dog;
        END_ENTITY;

        ENTITY pet_shows_dot_dog;
          breed : STRING;
        END_ENTITY;

        ENTITY show;
          dogs : SET [1:?] OF pet_shows_dot_dog;
        END_ENTITY;

        END_SCHEMA;
      EXP
    end

    it "un-munges and aliases collisions by default" do
      out, _err, code = run_cli(["decompose", clash_longform])
      aggregate_failures do
        expect(code).to eq(0)
        expect(out.scan("ENTITY dog;").size).to eq(2)
        expect(out).to include("USE FROM farming")
        expect(out).to include("USE FROM pet_shows")
        expect(out).to include("dog AS pet_shows_dot_dog")
        reparsed = Expressir::Express::Parser.from_exp(
          out, skip_references: true
        )
        expect(reparsed.schemas.map(&:id)).to contain_exactly(
          "main_lf", "farming", "pet_shows"
        )
      end
    end

    it "keeps longform names with --no-unmunge" do
      out, _err, code = run_cli(["decompose", clash_longform, "--no-unmunge"])
      aggregate_failures do
        expect(code).to eq(0)
        expect(out).to include("ENTITY farming_dot_dog;")
        expect(out).to include("ENTITY pet_shows_dot_dog;")
        expect(out).not_to include("ENTITY dog;")
      end
    end
  end

  it "selects a schema from a multi-schema input with --schema" do
    multi = write_file("multi.exp", <<~EXP)
      SCHEMA first;
      ENTITY a;
        x : INTEGER;
      END_ENTITY;
      END_SCHEMA;

      SCHEMA second;
      ENTITY b;
        y : STRING;
      END_ENTITY;
      END_SCHEMA;
    EXP
    _out, err, code = run_cli(["decompose", multi])
    expect(code).to eq(1)
    expect(err).to include("pass --schema")

    out, _err, code = run_cli(["decompose", multi, "--schema", "SECOND"])
    aggregate_failures do
      expect(code).to eq(0)
      expect(out).to include("SCHEMA second;")
      expect(out).to include("ENTITY b;")
      expect(out).not_to include("SCHEMA first;")
    end
  end

  it "reports input and plan errors cleanly" do
    bad_plan = write_file("bad.yaml", "root: [ghost_declaration]\n")
    _out, err, code = run_cli(["decompose", "/no/such/file.exp"])
    aggregate_failures do
      expect(code).to eq(1)
      expect(err).to include("file not found")
    end

    _out, err, code = run_cli(["decompose", longform_path, "--plan", bad_plan])
    aggregate_failures do
      expect(code).to eq(1)
      expect(err).to include("unknown declaration 'ghost_declaration'")
    end

    broken = write_file("broken.yaml", "root: [\n")
    _out, err, code = run_cli(["decompose", longform_path, "--plan", broken])
    aggregate_failures do
      expect(code).to eq(1)
      expect(err).to include("could not parse plan")
    end

    _out, err, code = run_cli(
      ["decompose", longform_path, "--schema", "missing_schema"],
    )
    aggregate_failures do
      expect(code).to eq(1)
      expect(err).to include("missing_schema")
    end
  end

  it "is listed in the CLI help" do
    out, _err, _code = run_cli(["help"])
    line = out.lines.find { |candidate| candidate.include?("decompose") }
    expect(line).not_to be_nil
    expect(line).to include("Decompose")
  end
end
