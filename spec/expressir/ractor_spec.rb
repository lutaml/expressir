# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

module RactorSpecProbe
  SOURCE = <<~EXP
    SCHEMA demo_schema;
      ENTITY demo_entity;
        x : STRING;
      WHERE
        wr1 : SIZEOF(x) > 0;
      END_ENTITY;
    END_SCHEMA;
    -- tail remark
  EXP

  P21_PATH = File.expand_path("../fixtures/p21/exchange_structure.p21", __dir__).freeze
  P21_SOURCE = File.read(P21_PATH).freeze
  FILES = %w[
    ../fixtures/p21/schema.exp
    ../fixtures/p21/annex_h_schema.exp
    ../fixtures/test_schema.exp
  ].map { |path| File.expand_path(path, __dir__).freeze }.freeze

  def self.run(which, arg = nil)
    case which
    when :parse_ruby
      model = Expressir::Express::Parser.from_exp(SOURCE, use_native: false)
      [:ok, model.schemas.size, model.schemas.first.id]
    when :parse_default
      model = Expressir::Express::Parser.from_exp(SOURCE)
      [:ok, model.schemas.size]
    when :parse_streaming
      model = Expressir::Express::Parser.from_exp(SOURCE, use_streaming: true)
      [:ok, model.schemas.size]
    when :format
      model = Expressir::Express::Parser.from_exp(SOURCE, use_native: false)
      [:ok, Expressir::Express::Formatter.new.format(model)]
    when :remarks
      [:ok, Expressir::Express::RemarkScanner.new(SOURCE).scan.map(&:text)]
    when :check
      model = Expressir::Express::Parser.from_exp(SOURCE, use_native: false)
      repository = Expressir::Model::Repository.new(files: [model])
      notes = Expressir::Express::Checker.new(repository).check.notes
      [:ok, notes.map(&:id)]
    when :registries
      [:ok,
       Expressir::Model::ModelElement.collection_registry.size,
       Expressir::Model::ModelElement.child_attributes_registry.size,
       Expressir::Express::NodePositionIndex::COLLECTION_REGISTRY.size,
       Expressir::Express::RemarkAttacher::EXPRESSION_CHILDREN.size,
       Expressir::Express::Formatter.format_registry.size,
       Expressir::Express::Builder.registered_types.size]
    when :attribute_lists
      [:ok,
       Expressir::Model::Declarations::Schema.collection_attributes_list.include?(:entities),
       Expressir::Model::Statements::If.child_attributes_list.include?(:expression)]
    when :coverage
      model = Expressir::Express::Parser.from_exp(SOURCE, use_native: false)
      report = Expressir::Coverage::Report.new(
        Expressir::Model::Repository.new(files: [model]),
      )
      [:ok, report.total_entities.size]
    when :config
      config = Expressir.configuration
      [:ok, config.benchmark_enabled?, config.benchmark_format,
       Expressir.root_path.to_s]
    when :p21
      population = Expressir::P21::Parser.parse(P21_SOURCE)
      [:ok, population.instances.size]
    when :misc
      [:ok, Expressir::Reference::GrammarCrosswalk.rows.size,
       Expressir::P28::Configuration.empty.class.to_s]
    when :from_files
      repository = Expressir::Express::Parser.from_files(
        arg, skip_references: true, max_processes: 2
      )
      [:ok, repository.files.size, repository.files.compact.size]
    when :parallel_files
      results = Expressir::Express::ParallelFiles.run(
        arg,
        max_processes: 2,
        parse: lambda do |file|
          Expressir::Express::Parser.from_file(file, skip_references: true)
        end,
      )
      [:ok, results.size, results.compact.size]
    when :native_core
      return [:skip] unless Expressir::Express::Core::NATIVE_AVAILABLE

      units = Expressir::Express::Core.scan_remarks(SOURCE, annotations: false)
      wire = Expressir::Express::Core.parse_to_model_hash(SOURCE, "demo.exp")
      model = Expressir::Model::ExpFile.from_hash(wire)
      formatted = Expressir::Express::Core.format_model_hash(
        model.to_hash, no_remarks: false, keep_untagged_remarks: false
      )
      [:ok, units.size, wire["schemas"].size, formatted.bytesize]
    when :lazy_repository
      repository = Expressir::Express::LazyRepository.new(arg)
      [:ok, repository.files.size, repository.to_eager.schemas.size]
    end
  rescue StandardError, NotImplementedError => e
    [:err, e.class.to_s, e.message.to_s]
  end
end

def ractor_value(ractor)
  ractor.respond_to?(:value) ? ractor.value : ractor.take
end

def ractor_run(which, arg = nil)
  ractor_value(Ractor.new(which, arg) do |method_name, argument|
    RactorSpecProbe.run(method_name, argument)
  end)
end

# rubocop:disable-next RSpec/DescribeClass
RSpec.describe "Expressir Ractor support" do
  # rubocop:disable-next RSpec/BeforeAfterAll
  before(:all) { Expressir.warm_for_ractors! }

  around do |example|
    previous_format = Expressir.configuration.benchmark_format
    example.run
  ensure
    Expressir.configuration.benchmark_format = previous_format
  end

  def skip_without_ractor_workers
    skip "Ractor workers are unavailable" unless defined?(Ractor)
    return unless Gem.win_platform? && Gem::Version.new(RUBY_VERSION) < Gem::Version.new("4.1")

    skip "worker Ractors deadlock on Windows before Ruby 4.1 (Ruby Bug #21537)"
  end

  it "reports the main context and per-Ractor local state" do
    expect(Expressir::Context.main?).to be(true)
    expect(Expressir::Context.local(:ractor_spec_probe) { :main }).to eq(:main)
    Expressir::Context.local_set(:ractor_spec_probe, :changed)
    expect(Expressir::Context.local_read(:ractor_spec_probe)).to eq(:changed)
    Expressir::Context.local_delete(:ractor_spec_probe)
  end

  it "publishes global read-only content and reads it in a worker" do
    skip_without_ractor_workers

    Expressir::Context.publish_global(:ractor_spec_snapshot, answer: 42)
    expect(Expressir::Context.global_read(:ractor_spec_snapshot)).to eq(answer: 42)

    result = ractor_value(Ractor.new do
      Expressir::Context.global_read(:ractor_spec_snapshot)
    end)
    expect(result).to eq(answer: 42)
  end

  it "parses on the Ruby lane in a worker" do
    skip_without_ractor_workers

    expect(ractor_run(:parse_ruby)).to eq([:ok, 1, "demo_schema"])
  end

  it "parses on the default lane in a worker" do
    skip_without_ractor_workers

    expect(ractor_run(:parse_default)).to eq([:ok, 1])
  end

  it "parses through the streaming lane in a worker" do
    skip_without_ractor_workers
    skip "the streaming lane needs the native extension" unless Expressir::Express::Core::NATIVE_AVAILABLE

    expect(ractor_run(:parse_streaming)).to eq([:ok, 1])
  end

  it "formats identically in a worker" do
    skip_without_ractor_workers

    model = Expressir::Express::Parser.from_exp(RactorSpecProbe::SOURCE, use_native: false)
    expected = Expressir::Express::Formatter.new.format(model)
    expect(ractor_run(:format)).to eq([:ok, expected])
  end

  it "scans remarks and runs the checker in a worker" do
    skip_without_ractor_workers

    expect(ractor_run(:remarks)).to eq([:ok, ["tail remark"]])
    expect(ractor_run(:check)).to eq([:ok, []])
  end

  it "reads the model and dispatch registries in a worker" do
    skip_without_ractor_workers

    expect(ractor_run(:registries)).to match(
      [:ok, a_value > 0, a_value > 0, a_value > 0, a_value > 0,
       a_value > 0, a_value > 0],
    )
    expect(ractor_run(:attribute_lists)).to eq([:ok, true, true])
    expect(ractor_run(:coverage)).to match([:ok, a_value > 0])
  end

  it "seeds configuration and keeps worker mutations local" do
    skip_without_ractor_workers

    Expressir.configuration.benchmark_format = "json"
    result = ractor_value(Ractor.new do
      config = Expressir.configuration
      seen = [config.benchmark_format, config.benchmark_enabled?]
      config.benchmark_format = "worker"
      seen << Expressir.configuration.benchmark_format
      seen
    end)
    expect(result).to eq(["json", false, "worker"])
    expect(Expressir.configuration.benchmark_format).to eq("json")
  end

  it "keeps root_path, P21, the crosswalk and the P28 default in a worker" do
    skip_without_ractor_workers

    expected_config = [
      Expressir.configuration.benchmark_enabled?,
      Expressir.configuration.benchmark_format,
      Expressir.root_path.to_s,
    ]
    expect(ractor_run(:config)).to eq([:ok, *expected_config])
    expect(ractor_run(:p21)).to eq([:ok, 5])
    expect(ractor_run(:misc)).to match([:ok, a_value > 0, "Expressir::P28::Configuration"])
  end

  it "parses several files and uses the fork-free worker path" do
    skip_without_ractor_workers

    expect(ractor_run(:from_files, RactorSpecProbe::FILES))
      .to eq([:ok, 3, 3])
    expect(ractor_run(:parallel_files, RactorSpecProbe::FILES))
      .to eq([:ok, 3, 3])
  end

  it "runs the native core entry points in a worker" do
    skip_without_ractor_workers
    skip "the native core is unavailable" unless Expressir::Express::Core::NATIVE_AVAILABLE

    result = ractor_run(:native_core)
    expect(result).to match([:ok, 1, 1, a_value > 0])
  end

  it "hydrates a compiled set through LazyRepository in a worker" do
    skip_without_ractor_workers
    skip "the compiled set needs the native extension" unless Expressir::Express::Core::NATIVE_AVAILABLE

    Dir.mktmpdir do |dir|
      path = File.join(dir, "set.bin").freeze
      Expressir::Express::Parser.from_files(
        [RactorSpecProbe::FILES.first], compiled_set: path, skip_references: false
      )
      expect(File.exist?(path)).to be(true)
      expect(ractor_run(:lazy_repository, path)).to eq([:ok, 1, 1])
    end
  end
end
