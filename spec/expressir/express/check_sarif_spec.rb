# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"

RSpec.describe Expressir::Express::CheckSarif do
  let(:tmpdirs) { [] }

  let(:support_dir) do
    dir = Dir.mktmpdir("exp-sarif-")
    tmpdirs << dir
    dir
  end

  after { tmpdirs.each { |d| FileUtils.remove_entry(d) } }

  def write_source(name, source)
    path = File.join(support_dir, "#{name}.exp")
    File.binwrite(path, source)
    path
  end

  def note_for(schema, id:, severity: :error, message: "message", node: nil)
    Expressir::Express::Checker::Note.new(
      id: id, severity: severity, schema: schema.id,
      message: message, node: node
    )
  end

  def sarif_for(repository, notes, **options)
    described_class.new(repository, notes, **options).to_h
  end

  describe "document shape" do
    let(:source) do
      <<~EXP
        SCHEMA bad;
        ENTITY e;
          items : LIST [5:2] OF STRING;
        END_ENTITY;
        END_SCHEMA;
      EXP
    end
    let(:path) { write_source("bad", source) }
    let(:repository) { Expressir::Express::Parser.from_file(path) }
    let(:schema) { repository.schemas.first }
    let(:notes) do
      [
        note_for(schema, id: :check_agg_type, severity: :error, message: "ENTITY e: aggregate 'items' bounds [5:2] are inverted"),
        note_for(schema, id: :check_where_name_pattern, severity: :warning, message: "Entity e: WHERE label 'oops' is not WR<n>"),
      ]
    end
    let(:document) { sarif_for(repository, notes) }

    it "emits a SARIF 2.1.0 document" do
      aggregate_failures do
        expect(document["version"]).to eq("2.1.0")
        expect(document["$schema"]).to include("sarif-2.1.0")
        expect(document["runs"].size).to eq(1)
      end
    end

    it "identifies the Expressir driver and its version" do
      driver = document.dig("runs", 0, "tool", "driver")
      aggregate_failures do
        expect(driver["name"]).to eq("Expressir")
        expect(driver["version"]).to eq(Expressir::VERSION)
        expect(driver["informationUri"]).to include("github.com/expressir/expressir")
      end
    end

    it "uses the explicit tool_version when given" do
      document = sarif_for(repository, notes, tool_version: "9.9.9")
      expect(document.dig("runs", 0, "tool", "driver", "version")).to eq("9.9.9")
    end

    it "declares Unicode code point columns" do
      expect(document.dig("runs", 0, "columnKind")).to eq("unicodeCodePoints")
    end

    it "registers one rule per unique rule id with descriptions and clauses" do
      rules = document.dig("runs", 0, "tool", "driver", "rules")
      aggregate_failures do
        expect(rules.map { |r| r["id"] }).to eq(
          %w[check_agg_type check_where_name_pattern],
        )
        expect(rules.map { |r| r.dig("shortDescription", "text") })
          .to all(be_a(String).and(be_truthy))
        expect(rules.first.dig("properties", "clause")).to eq("8.2")
        expect(rules.first.dig("defaultConfiguration", "level")).to eq("error")
        expect(rules.last.dig("defaultConfiguration", "level")).to eq("warning")
      end
    end

    it "maps severities to SARIF levels and keeps messages intact" do
      results = document.dig("runs", 0, "results")
      aggregate_failures do
        expect(results.map { |r| r["level"] }).to eq(%w[error warning])
        expect(results.map { |r| r["ruleId"] }).to eq(
          %w[check_agg_type check_where_name_pattern],
        )
        expect(results.map { |r| r.dig("message", "text") }).to eq(
          notes.map(&:message),
        )
        expect(results.map { |r| r["ruleIndex"] }).to eq([0, 1])
        expect(results.map { |r| r.dig("properties", "schema") }).to eq(%w[bad bad])
      end
    end

    it "wires every result to its schema file" do
      results = document.dig("runs", 0, "results")
      uris = results.map do |r|
        r.dig("locations", 0, "physicalLocation", "artifactLocation", "uri")
      end
      expect(uris.uniq).to eq([path])
    end

    it "sorts results deterministically regardless of input order" do
      first = sarif_for(repository, notes)
      second = sarif_for(repository, notes.reverse)
      rendered = Array.new(2) { described_class.new(repository, notes).to_json }
      aggregate_failures do
        expect(first).to eq(second)
        expect(rendered.uniq.size).to eq(1)
      end
    end
  end

  describe "locations" do
    let(:source) do
      <<~EXP
        SCHEMA geo;
        ENTITY point;
          x : REAL;
        END_ENTITY;
        END_SCHEMA;
      EXP
    end
    let(:path) { write_source("geo", source) }
    let(:exp_file) do
      Expressir::Express::Parser.from_file(path, use_core: false)
    end
    let(:schema) { exp_file.schemas.first }
    let(:entity) { schema.entities.first }

    it "marks the offending node's identifier when the note carries a node" do
      note = note_for(schema, id: :check_agg_type, node: entity,
                              message: "aggregate bounds")
      region = sarif_for(exp_file, [note])
        .dig("runs", 0, "results", 0, "locations", 0,
             "physicalLocation", "region")

      aggregate_failures do
        expect(region["startLine"]).to eq(2)
        expect(region["startColumn"]).to eq(8)
        expect(region["endLine"]).to eq(2)
        expect(region["endColumn"]).to eq(13)
      end
    end

    it "falls back to the schema declaration when the note has no node" do
      note = note_for(schema, id: :check_agg_type, node: nil,
                              message: "aggregate bounds")
      region = sarif_for(exp_file, [note])
        .dig("runs", 0, "results", 0, "locations", 0,
             "physicalLocation", "region")

      aggregate_failures do
        expect(region["startLine"]).to eq(1)
        expect(region["startColumn"]).to eq(8)
        expect(region["endColumn"]).to eq(11)
      end
    end

    it "omits the region when no source file is available" do
      exp_file = Expressir::Express::Parser.from_exp(<<~EXP)
        SCHEMA mem;
        ENTITY e;
          x : STRING;
        END_ENTITY;
        END_SCHEMA;
      EXP
      schema = exp_file.schemas.first
      note = note_for(schema, id: :check_unresolved_ref,
                              message: "unresolved reference 'y'")
      location = sarif_for(exp_file, [note])
        .dig("runs", 0, "results", 0, "locations", 0, "physicalLocation")

      aggregate_failures do
        expect(location["artifactLocation"]["uri"]).to eq("mem.exp")
        expect(location).not_to have_key("region")
      end
    end

    it "keeps a relative input path relative in the URI" do
      relative = "spec/fixtures/schemas/schema_with_unresolved_use.exp"
      repository = Expressir::Express::Parser.from_file(relative)
      result = Expressir::Express::Checker.new(repository).check
      uri = sarif_for(repository, result.notes)
        .dig("runs", 0, "results", 0, "locations", 0,
             "physicalLocation", "artifactLocation", "uri")

      expect(uri).to eq(relative)
    end

    it "percent-encodes spaces in artifact URIs" do
      spaced = File.join(support_dir, "with space.exp")
      File.binwrite(spaced, source)
      repository = Expressir::Express::Parser.from_file(spaced)
      schema = repository.schemas.first
      note = note_for(schema, id: :check_agg_type, message: "bounds")
      uri = sarif_for(repository, [note])
        .dig("runs", 0, "results", 0, "locations", 0,
             "physicalLocation", "artifactLocation", "uri")

      expect(uri).to include("with%20space.exp")
    end

    it "uses inline source bytes and artifact_path for inline models" do
      inline_source = <<~EXP
        SCHEMA bad;
        ENTITY e;
          items : LIST [5:2] OF STRING;
        END_ENTITY;
        END_SCHEMA;
      EXP
      inline_model = Expressir::Express::Parser.from_exp(inline_source)
      inline_checker = Expressir::Express::Checker.new(inline_model).check
      inline = described_class.new(
        inline_model, inline_checker.notes,
        inline_source: inline_source, artifact_path: "schemas\\bad.exp"
      ).to_h
      Dir.mktmpdir("exp-sarif-inline-") do |dir|
        reference = Dir.chdir(dir) do
          FileUtils.mkdir_p("schemas")
          File.binwrite("schemas/bad.exp", inline_source)
          repository = Expressir::Express::Parser.from_files(
            ["schemas/bad.exp"],
          )
          checker = Expressir::Express::Checker.new(repository).check
          described_class.new(repository, checker.notes).to_h
        end
        # The core checker returns notes without nodes, so the region falls
        # back to the schema declaration (line 1); the Ruby walk attaches the
        # offending attribute node (line 3).
        note = inline_checker.notes.first
        expected_line = if note.node
                          line_map = Expressir::Express::LineMap.new(
                            inline_source,
                          )
                          line_map.line_number(note.node.source_offset)
                        else
                          1
                        end
        aggregate_failures do
          expect(inline).to eq(reference)
          expect(inline.dig("runs", 0, "results", 0, "locations", 0,
                            "physicalLocation", "artifactLocation", "uri"))
            .to eq("schemas/bad.exp")
          expect(inline.dig("runs", 0, "results", 0, "locations", 0,
                            "physicalLocation", "region", "startLine"))
            .to eq(expected_line)
          expect(expected_line).to be_between(1, 5)
        end
      end
    end
  end

  describe "notes integration" do
    it "renders real Checker notes over an existing fixture" do
      path = "spec/fixtures/schemas/schema_with_unresolved_use.exp"
      repository = Expressir::Express::Parser.from_file(path)
      result = Expressir::Express::Checker.new(repository).check
      expect(result.notes).not_to be_empty

      document = sarif_for(repository, result.notes)
      results = document.dig("runs", 0, "results")
      aggregate_failures do
        expect(results.size).to eq(result.notes.size)
        expect(results.map { |r| r["ruleId"] }).to include("check_unresolved_ref")
        expect(results.map { |r| r["level"] }.uniq).to include("error")
        results.each do |result|
          location = result.dig("locations", 0, "physicalLocation")
          expect(location["artifactLocation"]["uri"]).to eq(path)
          expect(location["region"]).to be_a(Hash)
        end
      end
    end
  end

  describe "rule metadata" do
    it "covers every Checker note id" do
      expect(described_class::RULES.keys.sort)
        .to eq(Expressir::Reference::NoteCatalog.ids.sort)
    end

    it "gives every rule a non-empty description" do
      described_class::RULES.each do |id, meta|
        expect(meta[:description].to_s.strip).not_to be_empty, id
      end
      expect(described_class::RULES.values
        .select { |m| m.key?(:clause) }
        .map { |m| m[:clause] }).to all(be_a(String))
    end

    it "provides a fallback rule entry for an unknown note id" do
      exp_file = Expressir::Express::Parser.from_exp(
        "SCHEMA s; ENTITY e; x : STRING; END_ENTITY; END_SCHEMA;",
      )
      schema = exp_file.schemas.first
      note = note_for(schema, id: :future_check, message: "future finding")
      document = sarif_for(exp_file, [note])
      rule = document.dig("runs", 0, "tool", "driver", "rules", 0)

      aggregate_failures do
        expect(rule["id"]).to eq("future_check")
        expect(rule.dig("shortDescription", "text")).to eq("future check")
        expect(rule).not_to have_key("properties")
      end
    end

    it "extracts a clause citation from a note message into result properties" do
      exp_file = Expressir::Express::Parser.from_exp(
        "SCHEMA s; ENTITY e; x : STRING; END_ENTITY; END_SCHEMA;",
      )
      schema = exp_file.schemas.first
      cited = note_for(schema, id: :check_expr_operand_domain, message: "indexing requires an aggregate operand (12.6.1, 12.3.1, 12.5.1) (string)")
      plain = note_for(schema, id: :check_agg_type, message: "inverted bounds")
      results = sarif_for(exp_file, [cited, plain]).dig("runs", 0, "results")
      by_rule = results.to_h { |r| [r["ruleId"], r] }

      aggregate_failures do
        expect(by_rule["check_expr_operand_domain"]
          .dig("properties", "clause")).to eq("12.6.1, 12.3.1, 12.5.1")
        expect(by_rule["check_agg_type"]["properties"])
          .not_to have_key("clause")
      end
    end

    it "maps non-error severities to SARIF levels" do
      exp_file = Expressir::Express::Parser.from_exp(
        "SCHEMA s; ENTITY e; x : STRING; END_ENTITY; END_SCHEMA;",
      )
      schema = exp_file.schemas.first
      notes = [
        note_for(schema, id: :future_check, severity: :note, message: "n"),
        note_for(schema, id: :check_agg_type, severity: :info, message: "i"),
      ]
      document = sarif_for(exp_file, notes)
      results = document.dig("runs", 0, "results")

      expect(results.map { |r| r["level"] }).to eq(%w[note note])
    end
  end
end
