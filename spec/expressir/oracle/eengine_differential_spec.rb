# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "tmpdir"

# eengine operations differential (issue #1067): pretty, cleanup_parens,
# compare, patch and population validation against eengine 5.1.0.
#
# The always-on examples hold expressir to the committed goldens under
# spec/fixtures/oracle/eengine/golden/; the live examples run EENGINE_BIN
# (default ~/bin/eengine, tmp/oracle/eengine, or PATH) and skip with a
# notice when no binary is present.
EENGINE_KIND_BY_CLASS = {
  "Expressir::Model::Declarations::Constant" => "constant",
  "Expressir::Model::Declarations::Type" => "type",
  "Expressir::Model::Declarations::Entity" => "entity",
  "Expressir::Model::Declarations::SubtypeConstraint" => "subtype_constraint",
  "Expressir::Model::Declarations::Function" => "function",
  "Expressir::Model::Declarations::Rule" => "rule",
  "Expressir::Model::Declarations::Procedure" => "procedure",
}.freeze
EENGINE_COLLECTION_KINDS = {
  constants: "constant",
  types: "type",
  entities: "entity",
  subtype_constraints: "subtype_constraint",
  functions: "function",
  rules: "rule",
  procedures: "procedure",
}.freeze

RSpec.describe "eengine operations differential" do # rubocop:disable RSpec/DescribeClass
  def schema_fixture(*parts)
    OracleHelper.eengine_fixture("schemas", *parts)
  end

  def golden(name)
    File.read(OracleHelper.eengine_fixture("golden", name))
  end

  def golden_json(name)
    JSON.parse(golden(name))
  end

  def schema_fixture_text(name)
    File.read(schema_fixture(name))
  end

  def repository_for(name)
    Expressir::Express::Parser.from_file(schema_fixture(name), skip_references: true)
  end

  def schema_for(name)
    repository_for(name).schemas.find { |schema| schema.id == "small" }
  end

  def small_schema
    schema_for("small.exp")
  end

  def revised_schema
    schema_for("small-revised.exp")
  end

  def declaration_kind(schema, name)
    collection = EENGINE_COLLECTION_KINDS.keys.find do |candidates|
      Array(schema.public_send(candidates)).any? do |decl|
        decl.id&.downcase == name
      end
    end
    EENGINE_COLLECTION_KINDS.fetch(collection)
  end

  def kind_of(node)
    EENGINE_KIND_BY_CLASS.fetch(node.class.name)
  end

  # Expressir's declaration-level compare deltas in the same (kind, name)
  # shape eengine reports. Attribute-level sub-deltas are informational
  # and excluded (the entity-level :changed delta carries them).
  def expressir_compare(reference, revised)
    deltas = Expressir::Express::SchemaCompare.compare(reference, revised)
    added = []
    removed = []
    changed = []
    deltas.each do |delta|
      parts = delta.path.split(".")
      next unless parts.size == 2

      name = parts.last
      case delta.op
      when :added
        added << [kind_of(delta.node), name]
      when :removed
        removed << [declaration_kind(reference, name), name]
      when :changed
        changed << [kind_of(delta.node), name]
      end
    end
    {
      "added" => added.sort,
      "removed" => removed.sort,
      "modified" => changed.sort,
    }
  end

  def where_expressions(text)
    schema = Expressir::Express::Parser.from_exp(text, skip_references: true)
      .schemas.first
    schema.entities.flat_map do |entity|
      Array(entity.where_rules).map do |rule|
        [entity.id.downcase, rule.id.downcase, rule.expression.format]
      end
    end
  end

  def validate_notes(population_name)
    schema = repository_for("validate_schema.exp").schemas.first
    population = Expressir::P21::Parser.parse(
      File.read(schema_fixture(population_name)),
    )
    Expressir::P21::Validator.validate(population, schema).map do |note|
      {
        "id" => note.id.to_s,
        "severity" => note.severity.to_s,
        "instance" => note.instance,
        "message" => note.message.to_s,
      }
    end
  end

  describe "committed eengine goldens" do
    it "matches the golden pretty structure and expressir's own pretty output" do
      source = schema_fixture_text("small.exp")
      expected = OracleHelper.model_inventory(
        Expressir::Express::Parser.from_exp(source, skip_references: true)
          .schemas.first,
      )
      golden_schema = Expressir::Express::Parser.from_exp(
        golden("small-pretty.exp"), skip_references: true
      ).schemas.first
      expect(OracleHelper.model_inventory(golden_schema)).to eq(expected)

      formatted = Expressir::Express::PrettyFormatter.new.format(small_schema)
      own_schema = Expressir::Express::Parser.from_exp(
        formatted, skip_references: true
      ).schemas.first
      expect(OracleHelper.model_inventory(own_schema)).to eq(expected)
      expect(OracleHelper.fingerprint(formatted))
        .to eq(OracleHelper.fingerprint(golden("small-pretty.exp")))
    end

    it "keeps cleanup_parens declaration shape and the recorded where expressions" do
      expectation = golden_json("cleanup-parens.json")
      schema = small_schema
      Expressir::Express::CleanupParens.call(schema)
      expressions = schema.entities.flat_map do |entity|
        Array(entity.where_rules).map do |rule|
          [entity.id.downcase, rule.id.downcase, rule.expression.format]
        end
      end
      expect(expressions).to eq(expectation.fetch("expressir_where"))
      expect(where_expressions(golden("small-paren-clean.exp")))
        .to eq(expectation.fetch("eengine_where"))
      expect(OracleHelper.model_inventory(
               Expressir::Express::Parser.from_exp(
                 Expressir::Express::PrettyFormatter.new.format(schema),
                 skip_references: true,
               ).schemas.first,
             )).to eq(OracleHelper.model_inventory(
                        Expressir::Express::Parser.from_exp(
                          schema_fixture_text("small.exp"), skip_references: true
                        ).schemas.first,
                      ))
    end

    it "agrees with the golden declaration-level compare deltas" do
      expected = golden_json("compare.json")
      actual = expressir_compare(small_schema, revised_schema)
      expect(actual["added"]).to eq(expected["added"])
      expect(actual["removed"]).to eq(expected["removed"])
      expect(actual["modified"]).to eq(
        expected["modified"].map { |entry| [entry["kind"], entry["name"]] }.sort,
      )
    end

    it "matches the golden patched schema" do
      repository = repository_for("small.exp")
      patch = schema_fixture_text("small-patch.exp")
      patched = Expressir::Express::PatchSchema.apply(repository, patch)
      expect(patched.entities.map { |entity| entity.id.downcase }.sort)
        .to eq(%w[base child spare_renamed top])
      top = patched.entities.find { |entity| entity.id.downcase == "top" }
      expect(top.attributes.map(&:id)).to eq(["note"])

      formatted = Expressir::Express::PrettyFormatter.new.format(repository)
      golden_schema = Expressir::Express::Parser.from_exp(
        golden("small-patched.exp"), skip_references: true
      ).schemas.first
      own_schema = Expressir::Express::Parser.from_exp(
        formatted, skip_references: true
      ).schemas.first
      expect(OracleHelper.model_inventory(own_schema))
        .to eq(OracleHelper.model_inventory(golden_schema))
    end

    it "matches the golden patched schema with rewritten references" do
      repository = repository_for("rename-references.exp")
      patch = schema_fixture_text("rename-references-patch.exp")
      patched = Expressir::Express::PatchSchema.apply(repository, patch)
      expect(patched.types.map { |type| type.id.downcase })
        .to include("caption", "silhouette")
      expect(patched.entities.map { |entity| entity.id.downcase })
        .to include("node")

      formatted = Expressir::Express::PrettyFormatter.new.format(repository)
      golden_schema = Expressir::Express::Parser.from_exp(
        golden("rename-references-patched.exp"), skip_references: true
      ).schemas.first
      own_schema = Expressir::Express::Parser.from_exp(
        formatted, skip_references: true
      ).schemas.first
      expect(OracleHelper.model_inventory(own_schema))
        .to eq(OracleHelper.model_inventory(golden_schema))

      reparsed = Expressir::Express::Parser.from_exp(formatted)
      expect(Expressir::Express::Checker.new(reparsed, use_core: false)
        .check.errors).to be_empty
    end

    it "matches the golden population-validation expectations" do
      expectation = golden_json("validate.json")
      expect(validate_notes("population.p21")).to eq(expectation.fetch("valid"))
      expect(validate_notes("population-invalid.p21"))
        .to eq(expectation.fetch("invalid"))
      expect(validate_notes("population.p21")).to be_empty
      expect(validate_notes("population-invalid.p21").map { |note| note["id"] }.uniq.sort)
        .to eq(%w[p21_arity_mismatch p21_unknown_entity p21_unknown_reference])
    end
  end

  describe "live eengine binary" do
    before do
      unless OracleHelper.eengine_bin
        skip "eengine oracle not present (set EENGINE_BIN, default ~/bin/eengine, " \
             "or run rake oracle:fetch)"
      end
    end

    def run_eengine(out_dir, *args)
      out, err, status = OracleHelper.run(
        OracleHelper.eengine_bin, *args, "-out-dir", out_dir
      )
      { status: status, stdout: out, stderr: err }
    end

    it "matches the live pretty output structurally",
       oracle_operation: "eengine.pretty" do
      Dir.mktmpdir("eengine-oracle-") do |dir|
        result = run_eengine(
          dir, "--pretty", "-mode", "arm_longform",
          "-schema", schema_fixture("small.exp")
        )
        expect(result[:status].success?).to be(true), result[:stderr]
        exported = File.read(File.join(dir, "small-pretty.exp"))
        expect(OracleHelper.fingerprint(exported))
          .to eq(OracleHelper.fingerprint(schema_fixture_text("small.exp")))
        formatted = Expressir::Express::PrettyFormatter.new.format(small_schema)
        expect(OracleHelper.fingerprint(formatted))
          .to eq(OracleHelper.fingerprint(exported))
      end
    end

    it "matches the live cleanup_parens where expressions against the recording",
       oracle_operation: "eengine.cleanup_parens" do
      Dir.mktmpdir("eengine-oracle-") do |dir|
        result = run_eengine(
          dir, "--cleanup_parens", "-schema", schema_fixture("small.exp")
        )
        expect(result[:status].success?).to be(true), result[:stderr]
        exported = File.read(File.join(dir, "small-paren-clean.exp"))
        expectation = golden_json("cleanup-parens.json")
        expect(where_expressions(exported))
          .to eq(expectation.fetch("eengine_where"))
        expect(OracleHelper.fingerprint(exported))
          .to eq(OracleHelper.fingerprint(schema_fixture_text("small.exp")))
      end
    end

    it "matches the live compare notes against the golden and expressir deltas",
       oracle_operation: "eengine.compare" do
      expected = golden_json("compare.json")
      Dir.mktmpdir("eengine-oracle-") do |dir|
        result = run_eengine(
          dir, "--compare", "-mode", "arm_longform",
          "-trial_schema", schema_fixture("small-revised.exp"),
          "-reference_schema", schema_fixture("small.exp")
        )
        expect(result[:status].success?).to be(true), result[:stderr]
        text = File.read(
          File.join(dir, "EXPRESS_arm_longform_comparison_results.txt"),
        )
        live = OracleHelper.eengine_compare(text)
        expect(live["added"]).to eq(expected["added"])
        expect(live["removed"]).to eq(expected["removed"])
        expect(live["modified"])
          .to eq(expected["modified"])
        own = expressir_compare(small_schema, revised_schema)
        expect(own["added"]).to eq(live["added"])
        expect(own["removed"]).to eq(live["removed"])
        expect(own["modified"]).to eq(
          live["modified"].map { |entry| [entry["kind"], entry["name"]] }.sort,
        )
      end
    end

    it "matches the live patched schema and its structure",
       oracle_operation: "eengine.patch" do
      Dir.mktmpdir("eengine-oracle-") do |dir|
        result = run_eengine(
          dir, "--patch", "-mode", "arm_longform",
          "-schema", schema_fixture("small.exp"),
          "-patch_schema", schema_fixture("small-patch.exp")
        )
        expect(result[:status].success?).to be(true), result[:stderr]
        exported = File.read(File.join(dir, "small-patched.exp"))
        repository = Expressir::Express::Parser.from_file(
          schema_fixture("small.exp"), skip_references: true
        )
        Expressir::Express::PatchSchema.apply(
          repository, schema_fixture_text("small-patch.exp")
        )
        formatted = Expressir::Express::PrettyFormatter.new.format(repository)
        expect(OracleHelper.model_inventory(
                 Expressir::Express::Parser.from_exp(exported, skip_references: true)
                   .schemas.first,
               )).to eq(OracleHelper.model_inventory(
                          Expressir::Express::Parser.from_exp(formatted, skip_references: true)
                            .schemas.first,
                        ))
      end
    end

    it "matches the live patched schema with rewritten references",
       oracle_operation: "eengine.patch_references" do
      Dir.mktmpdir("eengine-oracle-") do |dir|
        result = run_eengine(
          dir, "--patch", "-mode", "arm_longform",
          "-schema", schema_fixture("rename-references.exp"),
          "-patch_schema", schema_fixture("rename-references-patch.exp")
        )
        expect(result[:status].success?).to be(true), result[:stderr]
        exported = File.read(File.join(dir, "rename-references-patched.exp"))
        repository = Expressir::Express::Parser.from_file(
          schema_fixture("rename-references.exp"), skip_references: true
        )
        Expressir::Express::PatchSchema.apply(
          repository, schema_fixture_text("rename-references-patch.exp")
        )
        formatted = Expressir::Express::PrettyFormatter.new.format(repository)
        expect(OracleHelper.model_inventory(
                 Expressir::Express::Parser.from_exp(formatted, skip_references: true)
                   .schemas.first,
               )).to eq(OracleHelper.model_inventory(
                          Expressir::Express::Parser.from_exp(exported, skip_references: true)
                            .schemas.first,
                        ))
      end
    end

    it "records the eengine --validate defect or compares population verdicts",
       oracle_operation: "eengine.validate" do
      manifest = JSON.parse(golden("manifest.json"))
      Dir.mktmpdir("eengine-oracle-") do |dir|
        valid_dir = File.join(dir, "valid")
        FileUtils.mkdir_p(valid_dir)
        valid = run_eengine(
          valid_dir, "--validate",
          "-schema", schema_fixture("validate_schema.exp"),
          "-population", schema_fixture("population.p21")
        )
        output = "#{valid[:stdout]} #{valid[:stderr]}"
        if OracleHelper.eengine_validate_defect?(output)
          # eengine 5.1.0/5.0.20 defect: run-op :validate does not bind
          # *parse-mode*; document it and assert expressir validates the
          # same fixture cleanly.
          expect(manifest.dig("validate", "eengine_5_1_0_defect"))
            .to eq("*PARSE-MODE* has invalid value NIL")
          expect(valid[:status].success?).to be(false)
        else
          expect(valid[:status].success?).to be(true), output
        end
        expect(validate_notes("population.p21")).to be_empty

        invalid_dir = File.join(dir, "invalid")
        FileUtils.mkdir_p(invalid_dir)
        invalid = run_eengine(
          invalid_dir, "--validate",
          "-schema", schema_fixture("validate_schema.exp"),
          "-population", schema_fixture("population-invalid.p21")
        )
        unless OracleHelper.eengine_validate_defect?(
          "#{invalid[:stdout]} #{invalid[:stderr]}",
        )
          expect(invalid[:status].success?).to be(false), invalid[:stderr]
        end
        expect(validate_notes("population-invalid.p21")).not_to be_empty
      end
    end
  end
end
