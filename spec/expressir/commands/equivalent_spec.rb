# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"

RSpec.describe "expressir equivalent" do # rubocop:disable RSpec/DescribeClass
  let(:tmpdir) { Dir.mktmpdir("equivalent-cli-") }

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

  def shortform_sources
    {
      "support.exp" => <<~EXP,
        SCHEMA support;
        TYPE label = STRING;
        END_TYPE;
        ENTITY base_thing;
          x : INTEGER;
        END_ENTITY;
        FUNCTION helper(n : INTEGER) : INTEGER;
          RETURN (n + 1);
        END_FUNCTION;
        END_SCHEMA;
      EXP
      "root.exp" => <<~EXP,
        SCHEMA root;
        USE FROM support (base_thing);
        REFERENCE FROM support (label AS ident, helper);
        ENTITY child SUBTYPE OF (base_thing);
          name : ident;
        END_ENTITY;
        RULE r FOR (child);
          WHERE ok : helper(1) > 0;
        END_RULE;
        END_SCHEMA;
      EXP
    }
  end

  def write_shortform(sources = shortform_sources)
    sources.each { |name, source| write_file(name, source) }
    root_name = sources.keys.find { |name| name.start_with?("root") } ||
      sources.keys.first
    File.join(tmpdir, root_name)
  end

  def parsed_shortform(root_path)
    files = Dir.glob(File.join(File.dirname(root_path), "*.exp"))
    repo = Expressir::Express::Parser.from_files(files, skip_references: true)
    declared = File.read(root_path)[/^SCHEMA\s+(\w+)/i, 1]
    root = repo.schemas.find { |schema| schema.id.casecmp?(declared) }
    [root, repo]
  end

  def write_longform(name, root_path: nil, **options)
    root_path ||= write_shortform
    root, repo = parsed_shortform(root_path)
    schema = Expressir::Express::Shtolo.new(
      root, repo,
      longform_name: options[:longform_name] || "#{root.id}_lf",
      extenders: options[:extenders] || :all,
      prune: options.fetch(:prune, true),
      typeof: options.fetch(:typeof, false),
      native: false
    ).flatten.schema
    yield schema if block_given?
    path = File.join(tmpdir, name)
    File.write(path, Expressir::Express::Formatter.format(schema))
    path
  end

  it "accepts a short-form root and its flattened longform" do
    root_path = write_shortform
    longform_path = write_longform("root_lf.exp")
    out, _err, code = run_cli(["equivalent", root_path, longform_path])

    aggregate_failures do
      expect(code).to eq(0)
      expect(out).to include("Equivalent: short-form root matches longform root_lf")

      json_out, _json_err, json_code = run_cli(
        ["equivalent", root_path, longform_path, "--format", "json"],
      )
      expect(json_code).to eq(0)
      payload = JSON.parse(json_out)
      expect(payload).to include(
        "equivalent" => true,
        "root" => "root",
        "longform_name" => "root_lf",
        "differences" => [],
      )
    end
  end

  it "writes the report to --output" do
    root_path = write_shortform
    longform_path = write_longform("root_lf.exp")
    report_path = File.join(tmpdir, "report.txt")
    out, _err, code = run_cli(
      ["equivalent", root_path, longform_path, "--output", report_path],
    )

    aggregate_failures do
      expect(code).to eq(0)
      expect(out).to include(report_path)
      expect(File.read(report_path)).to include("Equivalent:")
    end
  end

  it "generates the longform when LONGFORM is omitted" do
    root_path = write_shortform
    out, _err, code = run_cli(
      ["equivalent", root_path, "--engine", "ruby", "--format", "json"],
    )
    payload = JSON.parse(out)
    aggregate_failures do
      expect(code).to eq(0)
      expect(payload["equivalent"]).to be(true)
      expect(payload["longform_name"]).to eq("root_lf")
    end

    out, _err, code = run_cli(
      ["equivalent", root_path, "--engine", "ruby",
       "--longform-name", "custom_lf", "--format", "json"],
    )
    payload = JSON.parse(out)
    aggregate_failures do
      expect(code).to eq(0)
      expect(payload["longform_name"]).to eq("custom_lf")
    end
  end

  it "integrates with the flatten command's longform output" do
    root_path = write_shortform
    longform_path = File.join(tmpdir, "flattened.exp")
    out, _err, code = run_cli(
      ["flatten", root_path, "--output", longform_path,
       "--longform_name", "root_lf"],
    )
    expect(code).to eq(0)
    expect(out).to include(longform_path)

    out, _err, code = run_cli(["equivalent", root_path, longform_path])
    aggregate_failures do
      expect(code).to eq(0)
      expect(out).to include("Equivalent:")
    end
  end

  it "reports differences and exits 1" do
    root_path = write_shortform
    longform_path = write_longform("mutated.exp") do |schema|
      child = schema.entities.find { |entity| entity.id == "child" }
      child.attributes.first.type = Expressir::Model::DataTypes::Integer.new
    end
    out, err, code = run_cli(["equivalent", root_path, longform_path])

    aggregate_failures do
      expect(code).to eq(1)
      expect(out).to include("Not equivalent:")
      expect(out).to include("[attribute_difference]")
      expect(out).to include("9.2.1.4")
      expect(err).to include("structural difference(s)")

      report_path = File.join(tmpdir, "mismatch-report.txt")
      report_out, _report_err, report_code = run_cli(
        ["equivalent", root_path, longform_path, "--output", report_path],
      )
      expect(report_code).to eq(1)
      expect(report_out).to include(report_path)
      expect(File.read(report_path)).to include("[attribute_difference]")

      json_out, _json_err, json_code = run_cli(
        ["equivalent", root_path, longform_path, "--format", "json"],
      )
      payload = JSON.parse(json_out)
      expect(json_code).to eq(1)
      expect(payload["equivalent"]).to be(false)
      difference = payload["differences"].find do |item|
        item["kind"] == "attribute_difference"
      end
      expect(difference).to include("path", "clause", "message")
      expect(difference["clause"]).to include("9.2.1.4")
    end
  end

  describe "options" do
    it "honours --extenders" do
      root_path = write_shortform(
        "support.exp" => <<~EXP,
          SCHEMA support;
          ENTITY base_thing;
            x : INTEGER;
          END_ENTITY;
          TYPE pick = EXTENSIBLE SELECT (base_thing);
          END_TYPE;
          END_SCHEMA;
        EXP
        "root.exp" => <<~EXP,
          SCHEMA root;
          USE FROM support (base_thing, pick);
          ENTITY box;
            p : pick;
          END_ENTITY;
          END_SCHEMA;
        EXP
      )
      longform_path = write_longform("none.exp", root_path: root_path,
                                                 extenders: :none)

      out, _err, code = run_cli(
        ["equivalent", root_path, longform_path, "--extenders", "none"],
      )
      expect(code).to eq(0)
      expect(out).to include("Equivalent:")

      out, _err, code = run_cli(["equivalent", root_path, longform_path])
      aggregate_failures do
        expect(code).to eq(1)
        expect(out).to include("Not equivalent:")
        expect(out).to include("type_difference")
      end
    end

    it "honours --no-prune" do
      root_path = write_shortform(
        "prune.exp" => <<~EXP,
          SCHEMA prune_demo;
          ENTITY e;
            v : INTEGER;
          END_ENTITY;
          FUNCTION orphan(x : INTEGER) : INTEGER;
            RETURN (x);
          END_FUNCTION;
          END_SCHEMA;
        EXP
      )
      longform_path = write_longform("prune_lf.exp", root_path: root_path,
                                                     prune: true)

      out, _err, code = run_cli(
        ["equivalent", root_path, longform_path,
         "--schema", "prune_demo"],
      )
      expect(code).to eq(0)
      expect(out).to include("Equivalent:")

      out, _err, code = run_cli(
        ["equivalent", root_path, longform_path, "--no-prune",
         "--schema", "prune_demo"],
      )
      aggregate_failures do
        expect(code).to eq(1)
        expect(out).to include("Not equivalent:")
        expect(out).to include("missing_declaration")
      end
    end

    it "honours --typeof" do
      root_path = write_shortform(
        "support.exp" => "SCHEMA support;\nENTITY base; END_ENTITY;\nEND_SCHEMA;\n",
        "root.exp" => <<~EXP,
          SCHEMA root;
          USE FROM support (base);
          ENTITY child SUBTYPE OF (base);
            x : INTEGER;
          END_ENTITY;
          END_SCHEMA;
        EXP
      )
      longform_path = write_longform("typed.exp", root_path: root_path,
                                                  typeof: true)
      text = File.read(longform_path)
      expect(text).to include("TYPEOF => (")
      File.write(longform_path, text.sub(/TYPEOF => \([^)]*\)/, "TYPEOF => ('WRONG')"))

      out, _err, code = run_cli(
        ["equivalent", root_path, longform_path, "--typeof"],
      )
      aggregate_failures do
        expect(code).to eq(1)
        expect(out).to include("Not equivalent:")
        expect(out).to include("typeof_remark_difference")
      end

      # Without --typeof the TYPEOF comments are generated metadata and
      # are ignored, so the schema compares equal.
      out, _err, code = run_cli(["equivalent", root_path, longform_path])
      expect(code).to eq(0)
      expect(out).to include("Equivalent:")
    end

    it "honours --ignore-remarks" do
      root_path = write_shortform(
        "docs.exp" => <<~EXP,
          SCHEMA docs;
          ENTITY child;
            name : STRING;
          END_ENTITY;
          END_SCHEMA;

          (*"docs.child.__description"
          the child documentation
          *)
        EXP
      )
      longform_path = write_longform(
        "docs_lf.exp", root_path: root_path, longform_name: "docs_lf"
      )
      text = File.read(longform_path)
      expect(text).to include("the child documentation")
      File.write(longform_path, text.gsub("the child documentation",
                                          "changed documentation"))

      out, _err, code = run_cli(
        ["equivalent", root_path, longform_path, "--schema", "docs"],
      )
      aggregate_failures do
        expect(code).to eq(1)
        expect(out).to include("remarks_difference")
      end

      out, _err, code = run_cli(
        ["equivalent", root_path, longform_path, "--schema", "docs",
         "--ignore-remarks"],
      )
      aggregate_failures do
        expect(code).to eq(0)
        expect(out).to include("Equivalent:")
      end
    end
  end

  describe "closure resolution" do
    let(:stepmod_dir) { File.join(tmpdir, "stepmod") }

    def write_stepmod
      write_file("stepmod/schemas/modules/support/arm.exp", <<~EXP)
        SCHEMA support_arm;
        TYPE label = STRING;
        END_TYPE;
        END_SCHEMA;
      EXP
      write_file("stepmod/schemas/modules/root/arm.exp", <<~EXP)
        SCHEMA root_arm;
        USE FROM support_arm (label);
        ENTITY e;
          x : label;
        END_ENTITY;
        END_SCHEMA;
      EXP
    end

    it "resolves the closure with --stepmod" do
      write_stepmod
      outside = write_file("outside/root.exp", <<~EXP)
        SCHEMA root_arm;
        USE FROM support_arm (label);
        ENTITY e;
          x : label;
        END_ENTITY;
        END_SCHEMA;
      EXP

      out, _err, code = run_cli(
        ["equivalent", outside, "--stepmod", stepmod_dir, "--engine", "ruby"],
      )
      aggregate_failures do
        expect(code).to eq(0)
        expect(out).to include("Equivalent: short-form root_arm")

        _out, err, fail_code = run_cli(
          ["equivalent", outside, "--engine", "ruby"],
        )
        expect(fail_code).to eq(1)
        expect(err).to include("not found")
      end
    end

    it "resolves the closure with --manifest" do
      write_stepmod
      outside = write_file("manifest_root.exp", <<~EXP)
        SCHEMA root_arm;
        USE FROM support_arm (label);
        ENTITY e;
          x : label;
        END_ENTITY;
        END_SCHEMA;
      EXP
      manifest = write_file("manifest.yaml", <<~YAML)
        schemas:
          root_arm:
            path: #{File.join(stepmod_dir, 'schemas/modules/root/arm.exp')}
          support_arm:
            path: #{File.join(stepmod_dir, 'schemas/modules/support/arm.exp')}
      YAML

      out, _err, code = run_cli(
        ["equivalent", outside, "--manifest", manifest, "--engine", "ruby"],
      )
      aggregate_failures do
        expect(code).to eq(0)
        expect(out).to include("Equivalent: short-form root_arm")
      end
    end
  end

  it "reports input and option errors cleanly" do
    root_path = write_shortform
    longform_path = write_longform("root_lf.exp")

    _out, err, code = run_cli(["equivalent", "/no/such/file.exp"])
    aggregate_failures do
      expect(code).to eq(1)
      expect(err).to include("file not found")
    end

    _out, err, code = run_cli(
      ["equivalent", root_path, longform_path, "--extenders", "some"],
    )
    aggregate_failures do
      expect(code).to eq(1)
      expect(err).to include("extenders must be one of")
    end

    _out, err, code = run_cli(
      ["equivalent", root_path, longform_path, "--format", "xml"],
    )
    aggregate_failures do
      expect(code).to eq(1)
      expect(err).to include("unsupported format")
    end

    _out, err, code = run_cli(
      ["equivalent", root_path, longform_path, "--engine", "bogus"],
    )
    aggregate_failures do
      expect(code).to eq(1)
      expect(err).to include("engine must be one of")
    end

    _out, err, code = run_cli(
      ["equivalent", root_path, longform_path, "--schema", "missing_schema"],
    )
    aggregate_failures do
      expect(code).to eq(1)
      expect(err).to include("missing_schema")
    end

    _out, err, code = run_cli(
      ["equivalent", root_path, "/no/such/longform.exp"],
    )
    aggregate_failures do
      expect(code).to eq(1)
      expect(err).to include("file not found")
    end
  end

  it "is listed in the CLI help" do
    out, _err, _code = run_cli(["help"])
    line = out.lines.find { |candidate| candidate.include?("equivalent") }
    expect(line).not_to be_nil
    expect(line).to include("equivalent")
    expect(line).to include("Check semantic")
  end
end
