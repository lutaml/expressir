# frozen_string_literal: true

require "spec_helper"
require "json"
require "stringio"
require "tmpdir"
require "fileutils"

RSpec.describe "expressir validate check --format" do # rubocop:disable RSpec/DescribeClass
  let(:tmpdirs) { [] }

  let(:support_dir) do
    dir = Dir.mktmpdir("exp-check-fmt-")
    tmpdirs << dir
    dir
  end

  let(:bad_source) do
    <<~EXP
      SCHEMA bad;
      ENTITY e;
        items : LIST [5:2] OF STRING;
      WHERE
        oops : TRUE;
      END_ENTITY;
      END_SCHEMA;
    EXP
  end

  let(:good_source) do
    <<~EXP
      SCHEMA good;
      ENTITY e;
        x : STRING;
      END_ENTITY;
      END_SCHEMA;
    EXP
  end

  let(:warning_source) do
    <<~EXP
      SCHEMA warn_only;
      ENTITY e;
        x : STRING;
      WHERE
        oops : TRUE;
      END_ENTITY;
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
    ensure
      $stdout = orig_out
      $stderr = orig_err
    end
    [out.string, err.string, code]
  end

  describe "--format sarif" do
    it "writes a SARIF 2.1.0 document to stdout and exits 1 on errors" do
      bad = write_source("bad", bad_source)
      out, _err, code = capture(["validate", "check", "--format", "sarif", bad])
      document = JSON.parse(out)
      driver = document.dig("runs", 0, "tool", "driver")
      results = document.dig("runs", 0, "results")

      aggregate_failures do
        expect(code).to eq(1)
        expect(document["version"]).to eq("2.1.0")
        expect(document["$schema"]).to include("sarif-2.1.0")
        expect(driver["name"]).to eq("Expressir")
        expect(driver["version"]).to eq(Expressir::VERSION)
        expect(results).not_to be_empty
      end
    end

    it "carries rule metadata, levels, messages and locations" do
      bad = write_source("bad", bad_source)
      out, _err, _code = capture(["validate", "check", "--format", "sarif", bad])
      document = JSON.parse(out)
      rules = document.dig("runs", 0, "tool", "driver", "rules")
      results = document.dig("runs", 0, "results")
      rule_ids = rules.map { |r| r["id"] }

      aggregate_failures do
        expect(rule_ids).to include("check_agg_type", "check_where_name_pattern")
        expect(rules.to_h { |r| [r["id"], r] }
          .dig("check_agg_type", "properties", "clause")).to eq("8.2")
        expect(rules.to_h { |r| [r["id"], r] }
          .dig("check_agg_type", "defaultConfiguration", "level")).to eq("error")
        expect(results.map { |r| r["ruleId"] }).to include("check_agg_type")
        expect(results.map { |r| r["level"] }).to include("error", "warning")
        expect(results.map { |r| r.dig("message", "text") }).to all(be_a(String))
        expect(results.map { |r| r["ruleIndex"] }.uniq)
          .to all(be_between(0, rules.size - 1))
        results.each do |result|
          location = result.dig("locations", 0, "physicalLocation")
          expect(location.dig("artifactLocation", "uri")).to end_with("bad.exp")
          expect(location.dig("region", "startLine")).to be >= 1
        end
      end
    end

    it "writes --output instead of stdout and still exits 1 on errors" do
      bad = write_source("bad", bad_source)
      out_path = File.join(support_dir, "nested", "report.sarif")
      FileUtils.mkdir_p(File.dirname(out_path))
      out, _err, code = capture(
        ["validate", "check", "--format", "sarif", "--output", out_path, bad],
      )

      aggregate_failures do
        expect(code).to eq(1)
        expect(out).to include("SARIF report written to #{out_path}")
        document = JSON.parse(File.read(out_path))
        expect(document["version"]).to eq("2.1.0")
        expect(document.dig("runs", 0, "results")).not_to be_empty
      end
    end

    it "accepts -o as the output alias" do
      good = write_source("good", good_source)
      out_path = File.join(support_dir, "good.sarif")
      _out, _err, code = capture(
        ["validate", "check", "--format", "sarif", "-o", out_path, good],
      )
      aggregate_failures do
        expect(code).to eq(0)
        expect(JSON.parse(File.read(out_path))["version"]).to eq("2.1.0")
      end
    end

    it "exits 0 and emits no results for a clean schema" do
      good = write_source("good", good_source)
      out, _err, code = capture(["validate", "check", "--format", "sarif", good])
      document = JSON.parse(out)
      aggregate_failures do
        expect(code).to eq(0)
        expect(document.dig("runs", 0, "results")).to eq([])
        expect(document.dig("runs", 0, "tool", "driver", "rules")).to eq([])
      end
    end

    it "exits 0 for warnings-only findings" do
      warn_only = write_source("warn_only", warning_source)
      out, _err, code = capture(
        ["validate", "check", "--format", "sarif", warn_only],
      )
      results = JSON.parse(out).dig("runs", 0, "results")
      aggregate_failures do
        expect(code).to eq(0)
        expect(results.map { |r| r["level"] }).to eq(["warning"])
        expect(results.first["ruleId"]).to eq("check_where_name_pattern")
      end
    end

    it "is byte-identical across runs" do
      bad = write_source("bad", bad_source)
      first, = capture(["validate", "check", "--format", "sarif", bad])
      second, = capture(["validate", "check", "--format", "sarif", bad])
      expect(first).to eq(second)
    end
  end

  describe "existing formats" do
    it "keeps the default text output and treats --format text as identical" do
      bad = write_source("bad", bad_source)
      default_out, _err, default_code = capture(["validate", "check", bad])
      text_out, _err, text_code = capture(
        ["validate", "check", "--format", "text", bad],
      )

      aggregate_failures do
        expect(default_code).to eq(1)
        expect(text_code).to eq(1)
        expect(text_out).to eq(default_out)
        expect(default_out).to include("[error] check_agg_type:")
        expect(default_out).to include("1 error(s), 1 warning(s)")
      end
    end

    it "treats --format json as the existing --json report" do
      bad = write_source("bad", bad_source)
      json_flag, _err, json_code = capture(["validate", "check", "--json", bad])
      format_out, _err, format_code = capture(
        ["validate", "check", "--format", "json", bad],
      )
      parsed = JSON.parse(format_out)

      aggregate_failures do
        expect(json_code).to eq(1)
        expect(format_code).to eq(1)
        expect(format_out).to eq(json_flag)
        expect(parsed["valid"]).to be(false)
        expect(parsed["errors"]).not_to be_empty
        expect(parsed["warnings"]).not_to be_empty
      end
    end

    it "writes json to --output" do
      bad = write_source("bad", bad_source)
      out_path = File.join(support_dir, "report.json")
      out, _err, code = capture(
        ["validate", "check", "--format", "json", "-o", out_path, bad],
      )
      aggregate_failures do
        expect(code).to eq(1)
        expect(out).to include("JSON report written to #{out_path}")
        expect(JSON.parse(File.read(out_path))["valid"]).to be(false)
      end
    end

    it "accepts --json with --format json" do
      bad = write_source("bad", bad_source)
      _out, _err, code = capture(
        ["validate", "check", "--json", "--format", "json", bad],
      )
      expect(code).to eq(1)
    end

    it "rejects combining --json with a non-json format" do
      bad = write_source("bad", bad_source)
      _out, err, code = capture(
        ["validate", "check", "--json", "--format", "sarif", bad],
      )
      aggregate_failures do
        expect(code).to eq(1)
        expect(err).to include("cannot combine --json with --format sarif")
      end
    end

    it "rejects an unknown format" do
      bad = write_source("bad", bad_source)
      _out, err, code = capture(["validate", "check", "--format", "xml", bad])
      aggregate_failures do
        expect(code).to eq(1)
        expect(err).to include("unsupported format 'xml'")
      end
    end
  end
end
