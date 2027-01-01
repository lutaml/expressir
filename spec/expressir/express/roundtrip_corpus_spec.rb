# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Short -> long -> short round-trip gate (expressir#1087).
#
# The always-on examples use small multi-schema fixtures. The
# production-scale corpus gate over the STEPmod SRL module and resource
# sets is opt-in:
#
#   SHTOLO_ROUNDTRIP_CORPUS=1 bundle exec rspec \
#     spec/expressir/express/roundtrip_corpus_spec.rb
#
# Corpus location: STEPMOD_ROOT (default ~/src/mn/iso-10303). Bound the
# number of modules/resources with SHTOLO_ROUNDTRIP_MODULES_LIMIT and
# SHTOLO_ROUNDTRIP_RESOURCES_LIMIT (default 5 each).
#
# The gate runs the Ruby Annex G stages (`native: false`) so the result
# is identical on hosts with and without the Rust extension. The native
# core pipeline currently diverges from Annex G for multi-level and
# GENERIC_ENTITY-based SELECT folding (see the PR notes); running the
# gate against the core flatten is tracked as an expressir-rs follow-up.
RSpec.describe "short-form/long-form round-trip gate" do # rubocop:disable RSpec/DescribeClass
  def parse_repository(sources)
    Dir.mktmpdir("roundtrip-src-") do |dir|
      paths = sources.map do |name, source|
        path = File.join(dir, "#{name}.exp")
        File.write(path, source)
        path
      end
      Expressir::Express::Parser.from_files(paths, skip_references: true)
    end
  end

  def roundtrip(path, stepmod: nil)
    files = Expressir::Commands::ParityInputs
      .closure_paths(path, stepmod: stepmod)
      .select { |file| File.exist?(file) }
    repository = Expressir::Express::Parser.from_files(
      files, skip_references: true, max_processes: 1
    )
    declared = File.read(path)[/^SCHEMA\s+(\w+)/i, 1]
    root = repository.schemas.find do |schema|
      schema.id&.casecmp?(declared)
    end
    return ["root schema #{declared} not found", nil] unless root

    longform = Expressir::Express::Shtolo.new(
      root, repository,
      longform_name: root.id,
      native: false
    ).flatten.schema
    longform_text = Expressir::Express::Formatter.format(longform)
    begin
      reparsed_longform = Expressir::Express::Parser.from_exp(
        longform_text, skip_references: true
      ).schemas.first
    rescue StandardError => e
      return ["longform reparse failed: #{e.message[0, 200]}", nil]
    end
    longform_check = Expressir::Express::Equivalence.new(
      repository, reparsed_longform, root: root
    ).check
    unless longform_check.equivalent?
      return ["short/long: #{summarize(longform_check)}", nil]
    end

    decomposer = Expressir::Express::Decomposer.new(longform).decompose
    begin
      decomposed_repo = Expressir::Express::Parser.from_exp(
        decomposer.text, skip_references: true
      )
    rescue StandardError => e
      return ["decomposed reparse failed: #{e.message[0, 200]}", nil]
    end
    decomposed_root = decomposed_repo.schemas.find do |schema|
      schema.id&.casecmp?(decomposer.root_schema.id)
    end
    return ["decomposed root #{decomposer.root_schema.id} missing", nil] unless decomposed_root

    decomposed_check = Expressir::Express::Equivalence.new(
      decomposed_repo, longform, root: decomposed_root
    ).check
    unless decomposed_check.equivalent?
      return ["longform/decomposed: #{summarize(decomposed_check)}", nil]
    end

    reflattened = Expressir::Express::Shtolo.new(
      decomposed_root, decomposed_repo,
      longform_name: longform.id,
      native: false
    ).flatten.schema
    begin
      reparsed_reflattened = Expressir::Express::Parser.from_exp(
        Expressir::Express::Formatter.format(reflattened),
        skip_references: true,
      ).schemas.first
    rescue StandardError => e
      return ["reflattened reparse failed: #{e.message[0, 200]}", nil]
    end
    roundtrip_check = Expressir::Express::Equivalence.new(
      decomposed_repo, reparsed_reflattened, root: decomposed_root
    ).check
    unless roundtrip_check.equivalent?
      return ["short/long-roundtrip: #{summarize(roundtrip_check)}", nil]
    end

    [nil, decomposer.schemas.map(&:id)]
  end

  def summarize(result)
    result.differences.first(3).map do |difference|
      "#{difference.kind}@#{difference.path}: #{difference.message[0, 120]}"
    end.join("; ")
  end

  describe "always-on fixtures" do
    it "round-trips a multi-schema closure with interfaces and constraints" do
      Dir.mktmpdir("roundtrip-") do |dir|
        paths = {
          "support" => <<~EXP,
            SCHEMA support;
            CONSTANT
              max_len : INTEGER := 10;
            END_CONSTANT;
            TYPE label = STRING; END_TYPE;
            ENTITY base_thing;
              x : INTEGER;
            END_ENTITY;
            FUNCTION helper(n : INTEGER) : INTEGER;
              RETURN (n + 1);
            END_FUNCTION;
            END_SCHEMA;
          EXP
          "root" => <<~EXP,
            SCHEMA root;
            USE FROM support (base_thing);
            REFERENCE FROM support (label AS ident, max_len, helper);
            ENTITY child SUBTYPE OF (base_thing);
              name : ident;
            WHERE wr1 : LENGTH(name) <= max_len;
            END_ENTITY;
            SUBTYPE_CONSTRAINT thing_sc FOR base_thing;
              TOTAL_OVER (base_thing, child);
              ONEOF (child);
            END_SUBTYPE_CONSTRAINT;
            RULE r FOR (child);
              WHERE ok : helper(1) > 0;
            END_RULE;
            END_SCHEMA;
          EXP
        }.map do |name, source|
          path = File.join(dir, "#{name}.exp")
          File.write(path, source)
          path
        end
        expect(paths.size).to eq(2)
        failure, schemas = roundtrip(File.join(dir, "root.exp"))
        aggregate_failures do
          expect(failure).to be_nil
          expect(schemas).to eq(["root"])
        end
      end
    end

    it "round-trips a schema with SHTOLO clash munging" do
      Dir.mktmpdir("roundtrip-clash-") do |dir|
        paths = {
          "farming" => <<~EXP,
            SCHEMA farming;
            TYPE label_type = STRING; END_TYPE;
            ENTITY dog;
              name : STRING;
            END_ENTITY;
            ENTITY herder;
              dogs : SET OF dog;
              label : label_type;
            END_ENTITY;
            END_SCHEMA;
          EXP
          "pet_shows" => <<~EXP,
            SCHEMA pet_shows;
            USE FROM farming (label_type);
            ENTITY dog;
              breed : STRING;
            END_ENTITY;
            ENTITY show;
              dogs : SET [1:?] OF dog;
            END_ENTITY;
            END_SCHEMA;
          EXP
          "main" => <<~EXP,
            SCHEMA main;
            USE FROM farming (dog, herder);
            USE FROM pet_shows (dog AS show_dog, show);
            ENTITY kennel;
              primary : show_dog;
            END_ENTITY;
            END_SCHEMA;
          EXP
        }.map do |name, source|
          path = File.join(dir, "#{name}.exp")
          File.write(path, source)
          path
        end
        expect(paths.size).to eq(3)
        failure, schemas = roundtrip(File.join(dir, "main.exp"))
        aggregate_failures do
          expect(failure).to be_nil
          expect(schemas).to eq(%w[main farming pet_shows])
        end
      end
    end
  end

  describe "SRL module and resource corpus", :production_scale do
    let(:stepmod) do
      ENV.fetch("STEPMOD_ROOT", nil) ||
        File.expand_path("~/src/mn/iso-10303")
    end
    let(:modules_limit) do
      Integer(ENV.fetch("SHTOLO_ROUNDTRIP_MODULES_LIMIT", "5"), 10)
    end
    let(:resources_limit) do
      Integer(ENV.fetch("SHTOLO_ROUNDTRIP_RESOURCES_LIMIT", "5"), 10)
    end

    def corpus_root
      File.join(stepmod, "schemas")
    end

    before do
      skip "STEPmod corpus not present at #{corpus_root} (set STEPMOD_ROOT)" unless File.directory?(corpus_root)
      skip "set SHTOLO_ROUNDTRIP_CORPUS=1 to run" unless ENV["SHTOLO_ROUNDTRIP_CORPUS"]
    end

    def module_paths
      list = File.expand_path("../../fixtures/eeng/modules.lst", __dir__)
      names = File.exist?(list) ? File.readlines(list).map(&:strip).reject(&:empty?) : []
      names.filter_map do |name|
        path = File.join(corpus_root, "modules", name, "arm.exp")
        path if File.file?(path)
      end.first(modules_limit)
    end

    def resource_paths
      list = File.expand_path("../../fixtures/eeng/resources.lst", __dir__)
      names = File.exist?(list) ? File.readlines(list).map(&:strip).reject(&:empty?) : []
      names.filter_map do |name|
        dir = File.join(corpus_root, "resources", name)
        preferred = File.join(dir, "#{name}.exp")
        next preferred if File.file?(preferred)

        Dir.glob(File.join(dir, "*.exp"))
          .reject { |file| file.include?("-pretty") }
          .min
      end.first(resources_limit)
    end

    def run_gate(paths)
      failures = []
      processed = []
      paths.each do |path|
        failure, schemas = roundtrip(path, stepmod: stepmod)
        label = File.basename(File.dirname(path))
        if failure
          failures << "#{label}: #{failure}"
        else
          processed << [label, schemas.size]
        end
      end
      [processed, failures]
    end

    it "round-trips SRL module ARMs: short -> long -> short" do
      paths = module_paths
      expect(paths).not_to be_empty
      processed, failures = run_gate(paths)

      aggregate_failures do
        expect(failures).to be_empty,
                            "#{failures.size}/#{paths.size} module(s) failed: " \
                            "#{failures.join(' | ')}"
        expect(processed.size).to eq(paths.size)
        processed.each do |label, schema_count|
          expect(schema_count).to be >= 1, "#{label} produced no schema"
        end
      end
    end

    it "round-trips SRL resource schemas: short -> long -> short" do
      paths = resource_paths
      expect(paths).not_to be_empty
      processed, failures = run_gate(paths)

      aggregate_failures do
        expect(failures).to be_empty,
                            "#{failures.size}/#{paths.size} resource(s) failed: " \
                            "#{failures.join(' | ')}"
        expect(processed.size).to eq(paths.size)
        processed.each do |label, schema_count|
          expect(schema_count).to be >= 1, "#{label} produced no schema"
        end
      end
    end
  end
end
