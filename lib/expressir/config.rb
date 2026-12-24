module Expressir
  module Config
    CONFIG_SLOT = :__expressir_configuration__
    SNAPSHOT_SLOT = :__expressir_configuration_snapshot__

    def configure
      if block_given?
        result = yield configuration
        Expressir::Config.refresh_shared_state!(configuration)
        result
      end
    end

    def configuration
      if Expressir::Context.main?
        Expressir::Context.local(CONFIG_SLOT) { Configuration.new }
      else
        Expressir::Context.local(CONFIG_SLOT) do
          config = Configuration.new
          snapshot = Expressir::Context.global_read(SNAPSHOT_SLOT)
          config.apply_state(snapshot) if snapshot
          config
        end
      end
    end

    # Publish a shareable snapshot of the main Ractor's configuration so
    # workers spawned later seed their own Configuration from it.
    def self.refresh_shared_state!(config = nil)
      return unless Expressir::Context.main?

      config ||= Expressir.configuration
      Expressir::Context.publish_global(SNAPSHOT_SLOT, config.snapshot_state)
    end
  end

  class Configuration
    attr_reader :logs, :benchmark_enabled, :benchmark_ips, :benchmark_verbose,
                :benchmark_save, :benchmark_iterations, :benchmark_warmup, :benchmark_parallel,
                :benchmark_format

    def initialize
      @logs = %i(error)
      # Enable benchmarking via environment variable
      @benchmark_enabled = ENV["EXPRESSIR_BENCHMARK"] == "true"
      # Use benchmark-ips for detailed statistics
      @benchmark_ips = ENV["EXPRESSIR_BENCHMARK_IPS"] == "true"
      # Show verbose output for benchmarking
      @benchmark_verbose = ENV["EXPRESSIR_BENCHMARK_VERBOSE"] == "true"
      # Save benchmark results to file
      @benchmark_save = ENV["EXPRESSIR_BENCHMARK_SAVE"] == "true"
      # Number of iterations for benchmark-ips
      @benchmark_iterations = (ENV["EXPRESSIR_BENCHMARK_ITERATIONS"] || "3").to_i
      # Warmup time for benchmark-ips in seconds
      @benchmark_warmup = (ENV["EXPRESSIR_BENCHMARK_WARMUP"] || "1").to_i
      # Enable parallel processing (for future implementation)
      @benchmark_parallel = ENV["EXPRESSIR_BENCHMARK_PARALLEL"] == "true"
      # Output format for benchmark results (default, json, csv)
      @benchmark_format = ENV["EXPRESSIR_BENCHMARK_FORMAT"] || "default"
    end

    def logs=(value)
      @logs = value
      config_changed!
    end

    def benchmark_enabled=(value)
      @benchmark_enabled = value
      config_changed!
    end

    def benchmark_ips=(value)
      @benchmark_ips = value
      config_changed!
    end

    def benchmark_verbose=(value)
      @benchmark_verbose = value
      config_changed!
    end

    def benchmark_save=(value)
      @benchmark_save = value
      config_changed!
    end

    def benchmark_iterations=(value)
      @benchmark_iterations = value
      config_changed!
    end

    def benchmark_warmup=(value)
      @benchmark_warmup = value
      config_changed!
    end

    def benchmark_parallel=(value)
      @benchmark_parallel = value
      config_changed!
    end

    def benchmark_format=(value)
      @benchmark_format = value
      config_changed!
    end

    # Shareable state of every configuration setting.
    def snapshot_state
      {
        logs: @logs.nil? ? nil : Array(@logs).dup,
        benchmark_enabled: @benchmark_enabled,
        benchmark_ips: @benchmark_ips,
        benchmark_verbose: @benchmark_verbose,
        benchmark_save: @benchmark_save,
        benchmark_iterations: @benchmark_iterations,
        benchmark_warmup: @benchmark_warmup,
        benchmark_parallel: @benchmark_parallel,
        benchmark_format: @benchmark_format,
      }
    end

    # Seed a Configuration from a snapshot published by the main Ractor.
    def apply_state(state)
      @logs = state[:logs].nil? ? nil : Array(state[:logs]).dup
      @benchmark_enabled = state[:benchmark_enabled]
      @benchmark_ips = state[:benchmark_ips]
      @benchmark_verbose = state[:benchmark_verbose]
      @benchmark_save = state[:benchmark_save]
      @benchmark_iterations = state[:benchmark_iterations]
      @benchmark_warmup = state[:benchmark_warmup]
      @benchmark_parallel = state[:benchmark_parallel]
      @benchmark_format = state[:benchmark_format]
      self
    end

    # Helper methods for checking benchmark settings
    def benchmark_enabled?
      @benchmark_enabled
    end

    def benchmark_ips?
      @benchmark_enabled && @benchmark_ips
    end

    def benchmark_verbose?
      @benchmark_enabled && @benchmark_verbose
    end

    def benchmark_save?
      @benchmark_enabled && @benchmark_save
    end

    def benchmark_parallel?
      @benchmark_enabled && @benchmark_parallel
    end

    private

    def config_changed!
      Expressir::Config.refresh_shared_state!(self) if Expressir::Context.main?
    end
  end
end
