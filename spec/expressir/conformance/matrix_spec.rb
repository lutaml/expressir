# frozen_string_literal: true

require "spec_helper"
require "json"
require "yaml"

# Issue #1068: the public conformance matrix. The committed JSON and
# docs page must be byte-identical to the generator's output, every
# count must derive from the source it names, and every evidence link
# must resolve to a repository path.
RSpec.describe Expressir::Conformance::Matrix do
  let(:root) { Expressir.root.to_s }
  let(:matrix) { described_class.build(root: root) }
  let(:json) { described_class.render_json(matrix) }
  let(:adoc) { described_class.render_adoc(matrix) }

  def evidence_paths(node, paths = [])
    case node
    when Hash
      node.each do |key, value|
        if key == "evidence"
          paths.concat(Array(value))
        else
          evidence_paths(value, paths)
        end
      end
    when Array
      node.each { |item| evidence_paths(item, paths) }
    end
    paths
  end

  it "is deterministic and free of machine paths or timestamps" do
    first = described_class.render_json(described_class.build(root: root))
    second = described_class.render_json(described_class.build)
    expect(first).to eq(second)
    expect(first).not_to include(root)
    expect(first).not_to match(/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}/)
    expect(described_class.render_adoc(described_class.build(root: root)))
      .to eq(adoc)
  end

  it "matches the committed conformance-matrix.json" do
    path = File.join(root, described_class::JSON_PATH)
    expect(File.read(path)).to eq(json)
  end

  it "matches the committed docs/_pages/conformance.adoc" do
    path = File.join(root, described_class::ADOC_PATH)
    expect(File.read(path)).to eq(adoc)
  end

  it "lists only evidence paths that exist in the repository" do
    paths = evidence_paths(matrix)
    expect(paths).not_to be_empty
    missing = paths.uniq.reject { |path| File.exist?(File.join(root, path)) }
    expect(missing).to be_empty
  end

  it "computes the summary from the sections" do
    expect(matrix["summary"]).to eq(
      "checker_note_ids" => matrix["checker"]["note_count"],
      "checker_call_sites" => matrix["checker"]["call_site_count"],
      "eval_builtin_rows" => matrix["eval_builtins"]["counts"]["standard"],
      "eval_extensions" => matrix["eval_builtins"]["counts"]["extensions"],
      "dialect_changes" => matrix["dialects"]["change_count"],
      "dialect_migrations" => matrix["dialects"]["migration_count"],
      "p21_corpus_fixtures" => matrix["p21"]["corpus"]["fixtures"],
      "p21_baked_trees" => matrix["p21"]["corpus"]["baked_trees"],
      "p28_fixtures" => matrix["p28"]["fixtures"]["count"],
      "interop_gates" => matrix["interop"]["gate_count"],
      "interop_implemented" => matrix["interop"]["gates"].count { |gate| gate["status"] == "implemented" },
      "interop_partial" => matrix["interop"]["gates"].count { |gate| gate["status"] == "partial" },
      "lsp_capabilities" => matrix["lsp"]["capability_count"],
    )
  end

  it "mirrors the checker note catalog and clause citations" do
    checker = matrix["checker"]
    entries = Expressir::Reference::NoteCatalog.entries
    citations = Expressir::ValidationReceipt::Clauses::CLAUSE_CITATIONS
    expect(checker["note_count"]).to eq(entries.size)
    expect(checker["call_site_count"]).to eq(entries.values.sum)
    expect(checker["notes"].map { |note| note["id"] }).to eq(entries.keys.sort)
    checker["notes"].each do |note|
      expect(note["clause"]).to eq(citations[note["id"]]), note["id"]
      expect(note["call_sites"]).to eq(entries[note["id"]]), note["id"]
      expect(note["description"]).to be_a(String), note["id"]
      expect(note["status"]).to eq("implemented"), note["id"]
    end
    expect(checker["clause_families"].values.sum).to eq(entries.size)
  end

  it "mirrors the evaluator built-in matrix" do
    builtins = matrix["eval_builtins"]
    source = Expressir::Eval::BuiltinMatrix
    expect(builtins["counts"]).to eq(
      "constants" => source::CONSTANTS.size,
      "functions" => source::FUNCTIONS.size,
      "procedures" => source::PROCEDURES.size,
      "standard" => source::ROWS.size,
      "extensions" => source::EXTENSIONS.size,
    )
    expect(builtins["constants"].map { |row| row["clause"] })
      .to eq(source::CONSTANTS.map(&:clause))
    expect(builtins["functions"].map { |row| row["name"] })
      .to eq(source::FUNCTIONS.map(&:name))
    expect(builtins["procedures"].map { |row| row["name"] })
      .to eq(source::PROCEDURES.map(&:name))
    expect(builtins["extensions"].map { |row| row["name"] })
      .to eq(source::EXTENSIONS.map(&:name))
  end

  it "mirrors the dialect editions and the audited change list" do
    dialects = matrix["dialects"]
    changes_file = YAML.load_file(
      File.join(root, described_class::DIALECT_CHANGES),
    ).fetch("changes")
    expect(dialects["editions"])
      .to eq(Expressir::Express::Dialect::DIALECTS.map(&:to_s))
    expect(dialects["note_ids"])
      .to eq(Expressir::Express::Dialect::NOTE_IDS.map(&:to_s).sort)
    expect(dialects["change_count"]).to eq(changes_file.size)
    expect(dialects["changes"].map { |change| change["id"] })
      .to eq(changes_file.map { |change| change["id"] })
    expect(dialects["changes"].map { |change| change["clause"] })
      .to eq(changes_file.map { |change| change["clause"] })
    expect(dialects["migration_count"]).to eq(
      changes_file.count { |change| change["migration"] },
    )
    expect(dialects["changes"].map { |change| change.dig("migration", "direction") })
      .to eq(changes_file.map { |change| change.dig("migration", "direction") })
    expect(dialects["changes"].map { |change| change.dig("migration", "clause") })
      .to eq(changes_file.map { |change| change.dig("migration", "clause") })
  end

  it "counts the Part 21 corpus from the fixture directory" do
    p21 = matrix["p21"]
    corpus_dir = File.join(root, described_class::P21_CORPUS)
    files = Dir.glob(File.join(corpus_dir, "*.p21")).map { |path| File.basename(path) }.sort
    trees = Dir.glob(File.join(corpus_dir, "*.tree.json")).map { |path| File.basename(path) }.sort
    expect(p21["corpus"]["fixtures"]).to eq(files.size)
    expect(p21["corpus"]["baked_trees"]).to eq(trees.size)
    tiers = p21["corpus"]["tiers"]
    expect(tiers.sum { |tier| tier["count"] }).to eq(files.size)
    expect(tiers.flat_map { |tier| tier["fixtures"] }.sort).to eq(files)
    tiers.each do |tier|
      expect(tier["count"]).to eq(tier["fixtures"].size), tier["annex"]
      expect(tier["baked_trees"]).to eq(
        tier["fixtures"].count do |file|
          trees.include?(file.sub(/\.p21\z/, ".tree.json"))
        end,
      )
    end
    validator_files = Dir.glob(File.join(root, described_class::P21_FIXTURES, "*.p21"))
      .map { |path| File.basename(path) }.sort
    expect(p21["validator_fixtures"]["files"]).to eq(validator_files)
    expect(p21["validator_fixtures"]["count"]).to eq(validator_files.size)
  end

  it "mirrors the Part 28 fixtures and clause tiers" do
    p28 = matrix["p28"]
    fixtures = Dir.glob(File.join(root, described_class::P28_FIXTURES, "*"))
      .map { |path| File.basename(path) }.sort
    expect(p28["fixtures"]["files"]).to eq(fixtures)
    expect(p28["fixtures"]["count"]).to eq(fixtures.size)
    ids = p28["tiers"].map { |tier| tier["id"] }
    expect(ids).to include(
      "clause-7-default-binding", "clause-8-10-configured-binding",
      "clause-9-uos", "clause-5-9.2.1-document-envelope"
    )
    configured = p28["tiers"].find { |tier| tier["id"] == "clause-8-10-configured-binding" }
    expect(configured["status"]).to eq("implemented")
    expect(configured).not_to have_key("residuals")
    expect(p28["status"]).to eq("implemented")
  end

  it "covers the seven interchange round-trip gates" do
    interop = matrix["interop"]
    expect(interop["gates"].map { |gate| gate["id"] }.sort).to eq(
      %w[express-g json-schema mim owl shtolo xmi xsd],
    )
    expect(interop["gate_count"]).to eq(7)
    interop["gates"].each do |gate|
      if gate["status"] == "partial"
        expect(Array(gate["residuals"])).not_to be_empty, gate["id"]
      else
        expect(gate["status"]).to eq("implemented"), gate["id"]
        expect(gate).not_to have_key("residuals")
      end
    end
  end

  it "lists the LSP capabilities from the server" do
    lsp = matrix["lsp"]
    capabilities = Expressir::Lsp::Server.capabilities
    expect(lsp["capabilities"]).to eq(capabilities.keys.sort)
    expect(lsp["capability_count"]).to eq(capabilities.size)
    expect(lsp["position_encoding"]).to eq(Expressir::Lsp::Server::SUPPORTED_CHARACTERS)
    expect(lsp["server"]).to eq("expressir-lsp")
  end

  it "pins the engine-compat tiers and excludes gem release fields" do
    compat = JSON.parse(File.read(File.join(root, "ENGINE-COMPAT.json")))
    section = matrix["engine_compat"]
    %w[engine_commit ext crates npm pypi].each do |key|
      expect(section[key]).to eq(compat[key]), key
    end
    expect(section.keys).not_to include("rubygems", "released_at")
  end

  it "renders the docs page with every section" do
    expect(adoc).to start_with("---\ntitle: Conformance matrix\n")
    expect(adoc).to include("= Conformance matrix")
    matrix["checker"]["notes"].each do |note|
      expect(adoc).to include("`#{note['id']}`")
    end
    matrix["dialects"]["changes"].each do |change|
      expect(adoc).to include("`#{change['id']}`")
    end
    matrix["interop"]["gates"].each do |gate|
      expect(adoc).to include("`#{gate['id']}`")
    end
    matrix["lsp"]["capabilities"].each do |capability|
      expect(adoc).to include("`#{capability}`")
    end
  end
end
