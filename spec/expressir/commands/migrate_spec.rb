# frozen_string_literal: true

require "spec_helper"
require "json"
require "stringio"
require "tmpdir"
require "fileutils"

RSpec.describe "expressir migrate", :ruby_lane do # rubocop:disable RSpec/DescribeClass
  let(:tmpdirs) { [] }

  let(:support_dir) do
    dir = Dir.mktmpdir("exp-migrate-")
    tmpdirs << dir
    dir
  end

  let(:legacy_source) do
    <<~EXP
      SCHEMA legacy;
        TYPE colour = ENUMERATION OF (red);
        END_TYPE;
        ENTITY sup SUPERTYPE OF (ONEOF(a, b));
        END_ENTITY;
        ENTITY a SUBTYPE OF (sup);
        END_ENTITY;
        ENTITY b SUBTYPE OF (sup);
        END_ENTITY;
      END_SCHEMA;
    EXP
  end

  let(:modern_source) do
    <<~EXP
      SCHEMA modern;
        TYPE colour = EXTENSIBLE ENUMERATION OF (red);
        END_TYPE;
        TYPE more = ENUMERATION BASED_ON colour WITH (blue);
        END_TYPE;
        ENTITY sup; END_ENTITY;
        ENTITY a SUBTYPE OF (sup); END_ENTITY;
        ENTITY b SUBTYPE OF (sup); END_ENTITY;
        SUBTYPE_CONSTRAINT sup_sc FOR sup;
          ONEOF(a, b);
        END_SUBTYPE_CONSTRAINT;
      END_SCHEMA;
    EXP
  end

  let(:unsupported_source) do
    <<~EXP
      SCHEMA bad;
        TYPE t = EXTENSIBLE SELECT;
        END_TYPE;
      END_SCHEMA;
    EXP
  end

  after { tmpdirs.each { |d| FileUtils.remove_entry(d) } }

  def write_source(name, source)
    path = File.join(support_dir, "#{name}.exp")
    File.write(path, source)
    path
  end

  def capture(args)
    orig_out = $stdout
    orig_err = $stderr
    out = StringIO.new
    err = StringIO.new
    $stdout = out
    $stderr = err
    code = 0
    begin
      Expressir::Cli.start(args)
    rescue SystemExit => e
      code = e.status
    rescue Thor::Error => e
      code = 1
      err.write(e.message)
    ensure
      $stdout = orig_out
      $stderr = orig_err
    end
    [out.string, err.string, code]
  end

  it "upgrades a 1994 schema to 2004 on stdout" do
    path = write_source("legacy", legacy_source)
    out, err, code = capture(["migrate", "--from", "1994", "--to", "2004", path])
    aggregate_failures do
      expect(code).to eq(0)
      expect(err).to be_empty
      expect(out).to include("SUBTYPE_CONSTRAINT sup_subtype_constraint FOR sup;")
      expect(out).to include("ONEOF(a, b);")
      expect(out).not_to include("SUPERTYPE OF")
    end
  end

  it "downgrades a 2004 schema and writes the file with --output" do
    path = write_source("modern", modern_source)
    out_path = File.join(support_dir, "legacy.exp")
    out, err, code = capture(
      ["migrate", "--from", "10303-11:2004", "--to", "10303-11:1994",
       "--output", out_path, path],
    )
    aggregate_failures do
      expect(code).to eq(0)
      expect(out).to include("migrated schema written to #{out_path}")
      expect(err).to include("[warning] migration_enumeration_folded")
      text = File.read(out_path)
      expect(text).to include("ENUMERATION OF\n  (red,\n   blue);")
      expect(text).to include("TYPE more = colour;")
      expect(text).to include("SUPERTYPE OF (ONEOF(a, b));")
      expect(text).not_to include("SUBTYPE_CONSTRAINT")
    end
  end

  it "emits a JSON migration report with --format json" do
    path = write_source("modern", modern_source)
    out, err, code = capture(
      ["migrate", "--from", "2004", "--to", "1994", "--format", "json", path],
    )
    report = JSON.parse(out)
    aggregate_failures do
      expect(code).to eq(0)
      expect(err).to be_empty
      expect(report["from"]).to eq("10303-11:2004")
      expect(report["to"]).to eq("10303-11:1994")
      expect(report["changed"]).to be(true)
      expect(report["complete"]).to be(true)
      expect(report["text"]).to include("TYPE more = colour;")
      expect(report["diagnostics"].map { |d| d["id"] })
        .to include("migration_enumeration_folded")
    end
  end

  it "exits 1 with diagnostics for unsupported constructs" do
    path = write_source("bad", unsupported_source)
    out, err, code = capture(
      ["migrate", "--from", "2004", "--to", "1994", path],
    )
    aggregate_failures do
      expect(code).to eq(1)
      expect(out).to include("TYPE t = EXTENSIBLE SELECT;")
      expect(err).to include("[error] migration_unsupported_empty_constructed_type")
      expect(err).to include("8.4.2; Annex G G.2.4")
      expect(err).to include("migration incomplete")
    end
  end

  it "reports unsupported constructs in JSON with complete=false" do
    path = write_source("bad", unsupported_source)
    out, _err, code = capture(
      ["migrate", "--from", "2004", "--to", "1994", "--format", "json", path],
    )
    report = JSON.parse(out)
    aggregate_failures do
      expect(code).to eq(1)
      expect(report["complete"]).to be(false)
      expect(report["diagnostics"].first["severity"]).to eq("error")
      expect(report["diagnostics"].first["clause"]).to eq("8.4.2; Annex G G.2.4")
    end
  end

  it "requires --from and --to" do
    path = write_source("legacy", legacy_source)
    _out, err, code = capture(["migrate", path])
    aggregate_failures do
      expect(code).to eq(1)
      expect(err).to include("missing --from")
    end
  end

  it "rejects an invalid edition and an invalid format" do
    path = write_source("legacy", legacy_source)
    _out1, err1, code1 = capture(
      ["migrate", "--from", "1984", "--to", "2004", path],
    )
    _out2, err2, code2 = capture(
      ["migrate", "--from", "1994", "--to", "2004", "--format", "yaml", path],
    )
    aggregate_failures do
      expect(code1).to eq(1)
      expect(err1).to include("Invalid value '1984' for dialect")
      expect(code2).to eq(1)
      expect(err2).to include("unsupported format 'yaml'")
    end
  end

  it "rejects a missing file" do
    missing = File.join(support_dir, "nope.exp")
    _out, err, code = capture(
      ["migrate", "--from", "1994", "--to", "2004", missing],
    )
    aggregate_failures do
      expect(code).to eq(1)
      expect(err).to include("file not found")
    end
  end

  it "is listed in the CLI help" do
    out = capture_output { Expressir::Cli.start(["help"]) }
    expect(out).to include("migrate PATH")
  end

  def capture_output
    original = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = original
  end
end
