# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "spec_helper"
require "expressir"
require "tmpdir"

RSpec.describe Expressir::Profiles::Runner do
  def run_profile(name, **options)
    described_class.new(Expressir::Profiles.load(name), **options).run
  end

  %w[dpp-espr ap242 ifc].each do |profile_name|
    it "passes every check for the #{profile_name} profile fixtures" do
      profile = Expressir::Profiles.load(profile_name)
      report = run_profile(profile_name)
      data = report.data
      aggregate_failures do
        expect(report.passed?).to be(true)
        expect(data["profile"]).to eq(profile_name)
        expect(data["inputs"]["schemas"]).to eq(profile.fixture_schemas)
        expect(data["inputs"]["populations"]).to eq(profile.fixture_populations)
        expect(data["checks"].map { |c| c["id"] }).to eq(profile.check_ids)
        expect(data["checks"].map { |c| c["status"] }).to all(eq("passed"))
        expect(data["artifacts"].map { |a| a["format"] }).to eq(
          %w[json_schema owl shacl jsonld_context p28_xsd validation_receipt],
        )
        expect(data["artifacts"]).to all(satisfy { |a| a["bytes"].positive? })
        expect(data["summary"]).to include(
          "status" => "passed", "failed" => 0, "skipped" => 0,
        )
      end
    end
  end

  it "renders deterministic JSON and text reports without timestamps" do
    first = run_profile("dpp-espr")
    second = run_profile("dpp-espr")
    aggregate_failures do
      expect(first.render("json")).to eq(second.render("json"))
      expect(first.render("text")).to eq(second.render("text"))
      expect(first.render("json")).not_to include("generated_at")
      expect(first.render("text")).to include("status: passed")
    end
    document = JSON.parse(first.render("json"))
    expect(document["boundaries"]).not_to be_empty
    expect(document["roadmap"]).not_to be_empty
  end

  it "writes artifacts whose bytes match the recorded digests" do
    Dir.mktmpdir("profile-artifacts") do |dir|
      report = run_profile("dpp-espr", artifact_dir: dir)
      report.data["artifacts"].each do |artifact|
        path = File.join(dir, artifact["name"])
        expect(File.file?(path)).to be(true)
        expect(Digest::SHA256.hexdigest(File.binread(path)))
          .to eq(artifact["sha256"])
        expect(File.size(path)).to eq(artifact["bytes"])
      end
      receipt = File.read(File.join(dir, "validation-receipt.json"))
      expect(JSON.parse(receipt)).to have_key("receipt_digest")
      shacl = File.read(File.join(dir, "battery_passport.shacl.ttl"))
      expect(shacl).to include("sh:NodeShape")
    end
  end

  it "fails the checker check on an unresolved reference" do
    Dir.mktmpdir("profile-bad-schema") do |dir|
      path = File.join(dir, "bad.exp")
      File.write(path,
                 "SCHEMA bad;\nENTITY e;\n  x : missing_type;\nEND_ENTITY;\nEND_SCHEMA;\n")
      report = run_profile("ap242", paths: [path])
      checker = report.data["checks"]
        .find { |check| check["id"] == "iso-10303-11-semantic" }
      aggregate_failures do
        expect(report.passed?).to be(false)
        expect(checker["status"]).to eq("failed")
        expect(checker["findings"].map { |f| f["id"] })
          .to include("check_unresolved_ref")
        expect(report.data["summary"]["failed"]).to be_positive
      end
    end
  end

  it "fails the dialect check on deprecated inline subtype syntax" do
    Dir.mktmpdir("profile-dialect") do |dir|
      path = File.join(dir, "legacy.exp")
      File.write(path, <<~EXP)
        SCHEMA legacy;
        ENTITY geometry SUPERTYPE OF (ONEOF(point));
        END_ENTITY;
        ENTITY point SUBTYPE OF (geometry);
        END_ENTITY;
        END_SCHEMA;
      EXP
      report = run_profile("ap242", paths: [path])
      dialect = report.data["checks"]
        .find { |check| check["id"] == "iso-10303-11-dialect" }
      expect(dialect["status"]).to eq("failed")
      expect(dialect["findings"].map { |f| f["id"] })
        .to include("check_dialect_deprecated")
    end
  end

  it "fails Part 21 checks on an invalid population" do
    Dir.mktmpdir("profile-p21") do |dir|
      exp = File.join(dir, "s.exp")
      p21 = File.join(dir, "s.p21")
      File.write(exp, "SCHEMA s; ENTITY e; x : STRING; END_ENTITY; END_SCHEMA;")
      File.write(p21, <<~P21)
        ISO-10303-21;
        HEADER;
        FILE_DESCRIPTION(('t'),'2;1');
        FILE_NAME('s.p21','2027-01-01T00:00:00',(''),(''),'','','');
        FILE_SCHEMA(('S'));
        ENDSEC;
        DATA;
        #1=UNKNOWN_ENTITY('x');
        ENDSEC;
        END-ISO-10303-21;
      P21
      report = run_profile("ap242", paths: [exp, p21])
      p21_check = report.data["checks"]
        .find { |check| check["id"] == "p21-conformance" }
      expect(p21_check["status"]).to eq("failed")
      expect(p21_check["findings"].map { |f| f["id"] })
        .to include("p21_unknown_entity")
    end
  end

  it "skips population checks when only schema files are given" do
    Dir.mktmpdir("profile-schema-only") do |dir|
      exp = File.join(dir, "s.exp")
      File.write(exp, "SCHEMA s; ENTITY e; x : STRING; END_ENTITY; END_SCHEMA;")
      report = run_profile("ap242", paths: [exp])
      p21_check = report.data["checks"]
        .find { |check| check["id"] == "p21-conformance" }
      p28_check = report.data["checks"].find { |check| check["id"] == "p28-xsd-uos" }
      aggregate_failures do
        expect(report.passed?).to be(true)
        expect(p21_check["status"]).to eq("skipped")
        expect(p21_check["notes"].join).to include("no Part 21 populations")
        expect(p28_check["status"]).to eq("passed")
        expect(p28_check["notes"].join).to include("uos round-trip skipped")
        expect(report.data["summary"]["skipped"]).to eq(1)
      end
    end
  end

  it "runs explicit schema and population files" do
    fixtures = Expressir.root_path.join("spec/fixtures/p28")
    report = run_profile(
      "ap242",
      paths: [
        fixtures.join("translation_demo.exp").to_s,
        fixtures.join("translation_demo.p21").to_s,
      ],
    )
    aggregate_failures do
      expect(report.passed?).to be(true)
      expect(report.data["inputs"]["schemas"].first)
        .to include("translation_demo.exp")
      expect(report.data["artifacts"].map { |a| a["name"] }).to include(
        "translation_demo.schema.json",
        "translation_demo.shacl.ttl",
        "translation_demo.p28.xsd",
      )
    end
  end

  it "collects .exp and .p21 files from --corpus recursively" do
    Dir.mktmpdir("profile-corpus") do |dir|
      nested = File.join(dir, "nested")
      FileUtils.mkdir_p(nested)
      File.write(File.join(nested, "corpus_s.exp"),
                 "SCHEMA corpus_s; ENTITY c; name : STRING; END_ENTITY; END_SCHEMA;")
      File.write(File.join(nested, "corpus_s.p21"), <<~P21)
        ISO-10303-21;
        HEADER;
        FILE_DESCRIPTION(('t'),'2;1');
        FILE_NAME('corpus_s.p21','2027-01-01T00:00:00',(''),(''),'','','');
        FILE_SCHEMA(('CORPUS_S'));
        ENDSEC;
        DATA;
        #1=C('registry');
        ENDSEC;
        END-ISO-10303-21;
      P21
      report = run_profile("ap242", corpus: dir)
      aggregate_failures do
        expect(report.passed?).to be(true)
        expect(report.data["inputs"]["corpus"]).to eq(dir)
        expect(report.data["inputs"]["schemas"].first)
          .to end_with("nested/corpus_s.exp")
        expect(report.data["inputs"]["populations"].first)
          .to end_with("nested/corpus_s.p21")
      end
    end
  end

  it "honours the manifest corpus environment variable" do
    Dir.mktmpdir("profile-env-corpus") do |dir|
      File.write(File.join(dir, "env_s.exp"),
                 "SCHEMA env_s; ENTITY c; name : STRING; END_ENTITY; END_SCHEMA;")
      previous = ENV.fetch("EXPRESSIR_AP242_CORPUS", nil)
      ENV["EXPRESSIR_AP242_CORPUS"] = dir
      begin
        report = run_profile("ap242")
        aggregate_failures do
          expect(report.data["inputs"]["corpus"]).to eq(dir)
          expect(report.data["inputs"]["schemas"].first)
            .to end_with("env_s.exp")
        end
      ensure
        ENV["EXPRESSIR_AP242_CORPUS"] = previous
      end
    end
  end

  it "raises on missing files, unsupported inputs and invalid formats" do
    aggregate_failures do
      expect { run_profile("ap242", paths: ["/nonexistent/x.exp"]) }
        .to raise_error(Expressir::Error, /file not found/)
      expect { run_profile("nope") }
        .to raise_error(Expressir::InvalidOptionError)
    end
    Dir.mktmpdir("profile-unsupported") do |dir|
      path = File.join(dir, "notes.txt")
      File.write(path, "x")
      expect { run_profile("ap242", paths: [path]) }
        .to raise_error(Expressir::Error, /unsupported input file/)
    end
    report = run_profile("dpp-espr")
    expect { report.render("xml") }
      .to raise_error(Expressir::InvalidOptionError)
  end
end
