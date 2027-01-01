# frozen_string_literal: true

require "English"
require_relative "../lib/expressir/oracle/fetch"
require_relative "../lib/expressir/oracle/pins"
require_relative "../lib/expressir/oracle/report"

module OracleRake
  module_function

  ROOT = File.expand_path("..", __dir__)
  EENGINE_BIN = File.join(ROOT, "tmp", "oracle", "eengine")
  EEP_BIN = File.join(ROOT, "tmp", "oracle", "eep")
  EEP_X64_BIN = File.join(ROOT, "tmp", "oracle", "eep-x64")
  DEFAULT_CORPUS = File.expand_path("~/src/mn/iso-10303")
  DEFAULT_REPORT_DIR = File.join(ROOT, "tmp", "oracle", "report")

  ORACLE_SPECS = %w[
    spec/expressir/oracle/eengine_dot_differential_spec.rb
    spec/expressir/oracle/eengine_differential_spec.rb
    spec/expressir/oracle/eep_differential_spec.rb
  ].freeze

  CORPUS_SPECS = %w[
    spec/expressir/oracle/corpus_differential_spec.rb
    spec/expressir/express/shtolo_corpus_differential_spec.rb
    spec/expressir/express/shtolo_eengine_oracle_differential_spec.rb
  ].freeze

  def platform
    [Gem::Platform.local.os, Gem::Platform.local.cpu]
  end

  def fetch_eengine
    pins = Expressir::Oracle::Pins
    entry = Expressir::Oracle::Fetch.asset_for(pins::EENGINE_ASSETS, platform)
    unless entry
      abort "no eengine #{pins::EENGINE_VERSION} asset for " \
            "#{platform.join('-')}"
    end

    url = Expressir::Oracle::Fetch.release_url(
      pins::EENGINE_RELEASE_SOURCE, pins::EENGINE_TAG, entry[:asset]
    )
    downloaded = Expressir::Oracle::Fetch.ensure_asset(
      url: url, target: EENGINE_BIN, sha256: entry[:sha256],
    )
    if downloaded == :downloaded
      puts "eengine #{pins::EENGINE_VERSION} ready: #{EENGINE_BIN} " \
           "(#{entry[:sha256]})"
    else
      warn "eengine oracle already present: #{EENGINE_BIN}"
    end
  rescue RuntimeError => e
    abort "oracle:fetch failed: #{e.message}"
  end

  def fetch_eep
    pins = Expressir::Oracle::Pins
    entry = Expressir::Oracle::Fetch.asset_for(pins::EEP_ASSETS, platform)
    unless entry
      abort "no EEP #{pins::EEP_VERSION} asset for #{platform.join('-')} " \
            "(see #{pins::EEP_RELEASE_SOURCE})"
    end

    url = Expressir::Oracle::Fetch.release_url(
      pins::EEP_RELEASE_SOURCE, pins::EEP_TAG, entry[:asset]
    )
    if entry[:wrapper]
      fetch_eep_wrapped(url, entry)
    else
      downloaded = Expressir::Oracle::Fetch.ensure_asset(
        url: url, target: EEP_BIN, sha256: entry[:sha256],
      )
      if downloaded == :downloaded
        puts "EEP #{pins::EEP_VERSION} ready: #{EEP_BIN} (#{entry[:sha256]})"
      else
        warn "EEP oracle already present: #{EEP_BIN}"
      end
    end
  rescue RuntimeError => e
    abort "oracle:fetch_eep failed: #{e.message}"
  end

  def fetch_eep_wrapped(url, entry)
    pins = Expressir::Oracle::Pins
    binary = EEP_X64_BIN
    downloaded = Expressir::Oracle::Fetch.ensure_asset(
      url: url, target: binary, sha256: entry[:sha256],
    )
    wrapper = Expressir::Oracle::Fetch.wrapper_content(
      binary: binary, arch: entry[:wrapper],
    )
    current = File.file?(EEP_BIN) && File.executable?(EEP_BIN) &&
      File.read(EEP_BIN) == wrapper
    if downloaded == :downloaded || !current
      Expressir::Oracle::Fetch.write_wrapper(
        target: EEP_BIN, binary: binary, arch: entry[:wrapper],
      )
      puts "EEP #{pins::EEP_VERSION} ready: #{EEP_BIN} " \
           "(wrapper -> #{binary})"
    else
      warn "EEP oracle already present: #{EEP_BIN}"
    end
  end

  def differential
    env = {}
    eengine = resolve_binary(ENV.fetch("EENGINE_BIN", nil), [EENGINE_BIN, home_bin("eengine")])
    if eengine
      env["EENGINE_BIN"] = eengine
    else
      warn "oracle:differential: no eengine binary (set EENGINE_BIN or run " \
           "`rake oracle:fetch`); the eengine examples will skip"
    end
    eep = resolve_binary(ENV.fetch("EEP_BIN", nil), [EEP_BIN, home_bin("eep")])
    if eep
      env["EEP_BIN"] = eep
    else
      warn "oracle:differential: no EEP binary (set EEP_BIN or run " \
           "`rake oracle:fetch_eep`); the EEP examples will skip"
    end

    report_dir = ENV.fetch("ORACLE_REPORT_DIR", "")
    report_dir = DEFAULT_REPORT_DIR if report_dir.empty?
    env["ORACLE_REPORT_DIR"] = File.expand_path(report_dir)
    env["EXPRESSIR_PRODUCTION_SCALE"] = "1"

    configure_corpus(env, eengine)

    args = ["bundle", "exec", "rspec", *ORACLE_SPECS, *CORPUS_SPECS,
            "--require", "./tools/oracle_formatter",
            "--format", "progress", "--format", "OracleFormatter"]
    args.push("--tag", "~eep_legacy") unless include_legacy?

    unless system(env, *args)
      status = $CHILD_STATUS&.exitstatus
      raise "oracle:differential failed (exit #{status.inspect})"
    end
    report_path = File.join(env["ORACLE_REPORT_DIR"],
                            Expressir::Oracle::Report::MARKDOWN_FILENAME)
    puts "parity report: #{report_path}" if File.file?(report_path)
  rescue RuntimeError
    report_path = File.join(env["ORACLE_REPORT_DIR"],
                            Expressir::Oracle::Report::MARKDOWN_FILENAME)
    warn "oracle:differential failed; parity report: #{report_path}" if File.file?(report_path)
    raise
  end

  def configure_corpus(env, eengine)
    corpus = ENV["STEPMOD_ROOT"] || ENV["STEPMOD"] || DEFAULT_CORPUS
    unless File.directory?(corpus)
      warn "oracle:differential: no STEPmod corpus at #{corpus} (set " \
           "STEPMOD_ROOT); corpus subset examples will skip"
      return
    end

    corpus = File.expand_path(corpus)
    env["STEPMOD_ROOT"] = corpus
    env["STEPMOD"] = corpus if ENV["STEPMOD"].to_s.empty?
    env["STEPMOD_DIR"] = corpus if ENV["STEPMOD_DIR"].to_s.empty?
    env["SHTOLO_CORPUS"] = "1" unless ENV.key?("SHTOLO_CORPUS")
    env["ORACLE_CORPUS"] = "1" unless ENV.key?("ORACLE_CORPUS")
    if eengine && ENV["EENG_ORACLE"].to_s.empty?
      env["EENG_ORACLE"] = eengine
    end
  end

  def resolve_binary(explicit, candidates)
    unless explicit.nil? || explicit.empty?
      return File.executable?(explicit) ? explicit : nil
    end

    candidates.compact.find { |path| File.executable?(path) }
  end

  def home_bin(name)
    File.join(Dir.home, "bin", name)
  end

  def include_legacy?
    %w[1 true yes on].include?(ENV.fetch("ORACLE_INCLUDE_LEGACY", "")
      .to_s.strip.downcase)
  end
end

namespace :oracle do
  desc "Run the oracle differential (eengine #{Expressir::Oracle::Pins::EENGINE_VERSION} " \
       "+ EEP #{Expressir::Oracle::Pins::EEP_VERSION}) over the shared fixtures " \
       "and corpus subsets; writes the deterministic parity report"
  task :differential do
    OracleRake.differential
  end

  desc "Fetch the pinned eengine #{Expressir::Oracle::Pins::EENGINE_VERSION} " \
       "oracle into tmp/oracle/eengine"
  task :fetch do
    OracleRake.fetch_eengine
  end

  desc "Fetch the pinned EEP #{Expressir::Oracle::Pins::EEP_VERSION} oracle " \
       "into tmp/oracle/eep (Rosetta wrapper on Apple Silicon)"
  task :fetch_eep do
    OracleRake.fetch_eep
  end
end
