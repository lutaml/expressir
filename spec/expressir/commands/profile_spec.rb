# frozen_string_literal: true

require "json"
require "spec_helper"
require "stringio"
require "tmpdir"

RSpec.describe "expressir profile" do # rubocop:disable RSpec/DescribeClass
  def capture(args)
    original_stdout = $stdout
    original_stderr = $stderr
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
      $stdout = original_stdout
      $stderr = original_stderr
    end
    [out.string, err.string, code]
  end

  it "lists the profiles in text and JSON" do
    out, _err, code = capture(["profile", "list"])
    expect(code).to eq(0)
    expect(out).to include("dpp-espr")
    expect(out).to include("ap242")
    expect(out).to include("ifc")

    json_out, _err, json_code = capture(["profile", "list", "--format", "json"])
    entries = JSON.parse(json_out)
    dpp = entries.find { |entry| entry["id"] == "dpp-espr" }
    aggregate_failures do
      expect(json_code).to eq(0)
      expect(entries.map { |entry| entry["id"] }).to eq(%w[ap242 dpp-espr ifc])
      expect(dpp["standards"]).to include("ESPR-2024-1781", "BATTERY-2023-1542")
      expect(dpp["checks"]).to include("p21-conformance")
      expect(dpp["boundaries"]).not_to be_empty
    end
  end

  it "checks the shipped fixtures with exit 0" do
    out, _err, code = capture(["profile", "check", "ifc"])
    expect(code).to eq(0)
    expect(out).to include("profile: ifc")
    expect(out).to include("status: passed")
  end

  it "writes a JSON report to --output" do
    Dir.mktmpdir("profile-cli") do |dir|
      path = File.join(dir, "report.json")
      out, _err, code = capture(
        ["profile", "check", "dpp-espr", "--format", "json", "--output", path],
      )
      document = JSON.parse(File.read(path))
      aggregate_failures do
        expect(code).to eq(0)
        expect(out).to include("report written to #{path}")
        expect(document["profile"]).to eq("dpp-espr")
        expect(document.dig("summary", "status")).to eq("passed")
      end
    end
  end

  it "exits 1 when a check fails" do
    Dir.mktmpdir("profile-cli-fail") do |dir|
      bad = File.join(dir, "bad.exp")
      File.write(bad,
                 "SCHEMA bad;\nENTITY e;\n  x : missing_type;\nEND_ENTITY;\nEND_SCHEMA;\n")
      out, err, code = capture(
        ["profile", "check", "ap242", "--format", "json", bad],
      )
      document = JSON.parse(out)
      aggregate_failures do
        expect(code).to eq(1)
        expect(err).to include("failed check(s)")
        expect(document.dig("summary", "status")).to eq("failed")
      end
    end
  end

  it "exits 1 on an unknown profile" do
    _out, err, code = capture(["profile", "check", "nope"])
    expect(code).to eq(1)
    expect(err).to include("nope")
  end

  it "is registered in the CLI help" do
    out, _err, _code = capture(["help"])
    expect(out).to include("profile SUBCOMMAND")
  end
end
