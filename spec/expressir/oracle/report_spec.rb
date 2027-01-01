# frozen_string_literal: true

require "spec_helper"
require "json"
require "tmpdir"

RSpec.describe Expressir::Oracle::Report do
  let(:root) { Expressir.root.to_s }

  def example(description:, status:, operation: nil, pending: nil, error: nil)
    {
      "full_description" => description,
      "status" => status,
      "oracle_operation" => operation,
      "pending_message" => pending,
      "exception" => error,
    }
  end

  def catalog_sources
    %w[
      spec/expressir/oracle/eengine_dot_differential_spec.rb
      spec/expressir/oracle/eengine_differential_spec.rb
      spec/expressir/oracle/eep_differential_spec.rb
      spec/expressir/oracle/corpus_differential_spec.rb
      spec/expressir/express/shtolo_corpus_differential_spec.rb
      spec/expressir/express/shtolo_eengine_oracle_differential_spec.rb
    ].map { |path| File.read(File.join(root, path)) }.join("\n")
  end

  it "pins the oracle versions recorded in the committed manifests" do
    pins = Expressir::Oracle::Pins
    eengine = JSON.parse(
      File.read(File.join(root, "spec/fixtures/oracle/eengine/golden/manifest.json")),
    )
    eep = JSON.parse(
      File.read(File.join(root, "spec/fixtures/oracle/eep/golden/manifest.json")),
    )
    expect(eengine["version"]).to include(pins::EENGINE_VERSION,
                                          pins::EENGINE_TAG)
    expect(eep["version"]).to include(pins::EEP_VERSION)

    (pins::EENGINE_ASSETS.values + pins::EEP_ASSETS.values).each do |entry|
      expect(entry[:sha256]).to match(/\A[0-9a-f]{64}\z/)
    end
    pins::EENGINE_ASSETS.each_value do |entry|
      expect(entry[:asset]).to start_with("eengine-#{pins::EENGINE_VERSION}-")
    end
  end

  it "keeps the report catalog in sync with the spec metadata tags" do
    sources = catalog_sources
    required = described_class::REQUIRED_OPERATIONS.map { |op| op["id"] }
    excluded = described_class::EXCLUDED_OPERATIONS.map { |op| op["id"] }

    expect(required.uniq).to eq(required)
    required.each do |id|
      expect(sources).to include("oracle_operation: \"#{id}\"")
    end
    expect(sources).to include(":eep_legacy, oracle_operation: \"eep.legacy_xml\"")
    excluded.each do |id|
      expect(sources).to include("oracle_operation: \"#{id}\"")
    end

    known = required + excluded
    described_class::CLASSIFIED_DIVERGENCES.each do |entry|
      expect(known).to include(entry["operation"])
    end
  end

  it "builds a deterministic report from the example results" do
    examples = [
      example(description: "interface graph", status: "passed",
              operation: "eengine.dot.interface"),
      example(description: "eengine pretty", status: "pending",
              operation: "eengine.pretty",
              pending: "eengine oracle not present (set EENGINE_BIN)"),
      example(description: "eep pretty", status: "failed",
              operation: "eep.pretty",
              error: {
                "class" => "RSpec::Expectations::ExpectationNotMetError",
                "message" => "expected structure at /tmp/eep-oracle-123",
              }),
      example(description: "legacy xml", status: "passed",
              operation: "eep.legacy_xml"),
      example(description: "golden check", status: "passed"),
    ]

    report = described_class.build(examples: examples)
    summary = report["summary"]
    expect(summary["drift_detected"]).to be(true)
    expect(summary["covered_operations"]).to eq(2)
    expect(summary["passed_operations"]).to eq(1)
    expect(summary["failed_operations"]).to eq(1)
    expect(summary["skipped_required_operations"]).to eq(
      described_class::REQUIRED_OPERATIONS.size - 2,
    )
    expect(summary["excluded_operations"]).to eq(
      described_class::EXCLUDED_OPERATIONS.size,
    )
    expect(summary["oracle_examples"])
      .to eq("total" => 4, "passed" => 2, "failed" => 1, "pending" => 1)
    expect(summary["golden_checks"])
      .to eq("total" => 1, "passed" => 1, "failed" => 0, "pending" => 0)

    covered = report["covered_operations"].to_h { |op| [op["id"], op] }
    expect(covered["eep.pretty"]["status"]).to eq("failed")
    expect(covered["eep.pretty"]["examples"].first.dig("failure", "message"))
      .to eq("expected structure at <path>")
    expect(covered["eengine.dot.interface"]["divergences"]).to be_empty

    skipped = report["skipped_operations"]
    pending_op = skipped.find { |op| op["id"] == "eengine.pretty" }
    expect(pending_op["scope"]).to eq("required")
    expect(pending_op["reason"]).to eq("eengine oracle not present (set EENGINE_BIN)")
    legacy = skipped.find { |op| op["id"] == "eep.legacy_xml" }
    expect(legacy["scope"]).to eq("excluded")
    expect(legacy["reason"]).to include("excluded from CI scope")
    expect(legacy["optional_examples"].first["status"]).to eq("passed")

    expect(described_class.build(examples: examples)).to eq(report)
    json = described_class.render_json(report)
    expect(json).not_to include(root)
    expect(json).not_to match(/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}/)
    expect(json).not_to include("/tmp/")

    markdown = described_class.render_markdown(report)
    expect(markdown).to include("# Oracle differential parity report")
    expect(markdown).to include("## Covered operations")
    expect(markdown).to include("## Skipped operations")
    expect(markdown).to include("## Classified divergences")
    expect(markdown).to include("## Drift")
    expect(markdown).to include("eep.pretty")
    expect(described_class.render_markdown(described_class.build(examples: examples)))
      .to eq(markdown)
  end

  it "reports no drift when every required operation passes" do
    examples = described_class::REQUIRED_OPERATIONS.map do |op|
      example(description: op["id"], status: "passed",
              operation: op["id"])
    end

    report = described_class.build(examples: examples)
    expect(report["summary"]["drift_detected"]).to be(false)
    expect(report["summary"]["covered_operations"]).to eq(
      described_class::REQUIRED_OPERATIONS.size,
    )
    expect(report["summary"]["passed_operations"]).to eq(
      described_class::REQUIRED_OPERATIONS.size,
    )
    expect(report["summary"]["skipped_required_operations"]).to eq(0)
    expect(described_class.render_markdown(report)).not_to include("## Drift")
  end

  it "flags unregistered oracle operation metadata" do
    report = described_class.build(
      examples: [example(description: "stray", status: "passed",
                         operation: "eep.unregistered")],
    )
    expect(report["summary"]["drift_detected"]).to be(true)
    expect(report["summary"]["unregistered_operations"]).to eq(1)
    expect(report["skipped_operations"].map { |op| op["scope"] })
      .to include("unregistered")
  end

  it "keeps the workflow, docs and rake path in sync" do
    workflow = File.read(
      File.join(root, ".github/workflows/oracle-differential.yml"),
    )
    expect(workflow).to include(
      "schedule:",
      "workflow_dispatch:",
      "cron:",
      "bundle exec rake oracle:fetch",
      "bundle exec rake oracle:fetch_eep",
      "bundle exec rake oracle:differential",
      "hashFiles('lib/expressir/oracle/pins.rb')",
      "oracle-parity-report",
    )

    doc = File.read(
      File.join(root, "docs/_guides/compat/oracle-verification.adoc"),
    )
    expect(doc).to include(
      ".github/workflows/oracle-differential.yml",
      "bundle exec rake oracle:differential",
      "oracle-parity-report",
      "ORACLE_INCLUDE_LEGACY",
      "== Refreshing goldens",
    )

    guide = File.read(File.join(root, "spec/fixtures/oracle/README.md"))
    expect(guide).to include(
      "lib/expressir/oracle/pins.rb",
      "bundle exec rake oracle:fetch_eep",
      "oracle-parity-report",
      "## Regenerating",
    )
  end

  it "writes the json and markdown artifacts" do
    report = described_class.build(examples: [])
    Dir.mktmpdir("oracle-report-") do |dir|
      paths = described_class.write(report, dir: dir)
      expect(File.read(paths[:json])).to eq(described_class.render_json(report))
      expect(File.read(paths[:markdown]))
        .to eq(described_class.render_markdown(report))
      expect(File.basename(paths[:json]))
        .to eq(described_class::JSON_FILENAME)
      expect(File.basename(paths[:markdown]))
        .to eq(described_class::MARKDOWN_FILENAME)
    end
  end

  describe Expressir::Oracle::Fetch do
    it "resolves release assets and verifies pinned digests" do
      pins = Expressir::Oracle::Pins
      entry = described_class.asset_for(pins::EENGINE_ASSETS, %w[linux x86_64])
      expect(entry[:asset]).to eq("eengine-5.1.0-lnx-x86-64-sbcl")
      url = described_class.release_url(
        pins::EENGINE_RELEASE_SOURCE, pins::EENGINE_TAG, entry[:asset]
      )
      expect(url).to include("/releases/download/eeng-5.1.0/")

      Dir.mktmpdir("oracle-fetch-") do |dir|
        path = File.join(dir, "asset")
        File.write(path, "payload")
        digest = described_class.digest(path)
        expect(described_class.verified?(path, digest)).to be(true)
        expect(described_class.verified?(path, "0" * 64)).to be(false)
        expect(described_class.ensure_asset(
                 url: "https://invalid.example/asset", target: path,
                 sha256: digest
               )).to eq(:present)
      end
    end

    it "builds the Rosetta wrapper script for the EEP macOS asset" do
      script = described_class.wrapper_content(
        binary: "/path with space/eep-x64", arch: "arch -x86_64",
      )
      expect(script).to eq(
        "#!/bin/sh\nexec arch -x86_64 /path\\ with\\ space/eep-x64 \"$@\"\n",
      )
    end
  end
end
