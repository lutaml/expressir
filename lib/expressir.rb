require "pathname"
require "lutaml/model"

# lutaml 0.12.84 regression (lutaml/lutaml#2169): the native KV emitter
# no longer honours `serialize: false` — the fused path emits hydrate-only
# rules (leaking source, source_offset and source_length into to_hash /
# to_json), and the non-fused path evaluates their getters before the
# serialize check. The fix is absent from 0.12.85 as well, so keep plans
# containing hydrate-only rules on the Ruby emission lane for every
# release from 0.12.84 onward until the emitter carries the fix. The
# upstream fix adds `Lutaml::Native.emit_fusible_plan?`; skip the shim
# when that predicate is present.
if defined?(Lutaml::Model::VERSION) &&
    Gem::Version.new(Lutaml::Model::VERSION) >= Gem::Version.new("0.12.84")
  require "lutaml/native"

  unless Lutaml::Native.respond_to?(:emit_fusible_plan?, true)
    module Expressir
      # Compatibility shim for lutaml native KV emission without
      # hydrate-only rule filtering.
      module LutamlNativeEmitCompat
        def emit_model(model_class, register, instance, format, options,
                       mapping_override: nil)
          if mapping_override.nil? &&
              expressir_hydrate_only_plan?(model_class, format, register)
            return Lutaml::Native::NOT_HANDLED
          end

          super
        end

        def emit_json_source(model_class, register, instance, options = {})
          if expressir_hydrate_only_plan?(model_class, :json, register)
            return Lutaml::Native::NOT_HANDLED
          end

          super
        end

        private

        def expressir_hydrate_only_plan?(model_class, format, register)
          return false if defined?(Ractor) && Ractor.current != Ractor.main

          entry = plan_for(model_class, format.to_sym, register)
          entry.respond_to?(:result) && entry.result.respond_to?(:nodes) &&
            entry.result.nodes.each_value.any? do |node|
              node.rows.any? do |row|
                row.kind != :unmapped && row.rule && !row.rule.serialize?
              end
            end
        end
      end
    end

    Lutaml::Native.singleton_class.prepend(Expressir::LutamlNativeEmitCompat)
  end
end

# Liquid is intentionally NOT required here: lutaml's Liquefiable
# lazily loads it on first #to_liquid (lutaml#800), keeping ~170ms
# off the boot of every consumer that never renders Liquid templates.

# ..........................................................
# https://bugs.ruby-lang.org/issues/19319
# The issue is that this bug is fixed for 3.1 and above,
# but not for 3.0 or 2.7, so we need a "safe" function
# ..........................................................
if RUBY_VERSION < "3.1"
  class String
    def safe_downcase
      each_char.map(&:downcase).join
    end
  end
else
  class String
    def safe_downcase
      downcase
    end
  end
end

module Expressir
  # Namespace modules - autoload loads the namespace file which contains
  # autoload definitions for classes within that namespace
  autoload :Context, "#{__dir__}/expressir/context"
  autoload :Config, "#{__dir__}/expressir/config"
  extend Config

  autoload :Version, "#{__dir__}/expressir/version"
  autoload :Cache, "#{__dir__}/expressir/cache"
  autoload :Mapping, "#{__dir__}/expressir/mapping"
  autoload :P21, "#{__dir__}/expressir/p21"
  autoload :P28, "#{__dir__}/expressir/p28"
  autoload :Receipt, "#{__dir__}/expressir/receipt"
  autoload :ValidationReceipt, "#{__dir__}/expressir/validation_receipt"
  autoload :Reference, "#{__dir__}/expressir/reference"

  # Error classes — autoload the same errors.rb file from each name.
  # The first reference triggers the load; the file defines all 21 classes.
  autoload :Error, "#{__dir__}/expressir/errors"
  autoload :FileNotFoundError, "#{__dir__}/expressir/errors"
  autoload :ManifestNotFoundError, "#{__dir__}/expressir/errors"
  autoload :PackageNotFoundError, "#{__dir__}/expressir/errors"
  autoload :SchemaNotFoundError, "#{__dir__}/expressir/errors"
  autoload :UsageError, "#{__dir__}/expressir/errors"
  autoload :MissingRequiredArgumentError, "#{__dir__}/expressir/errors"
  autoload :InvalidOptionError, "#{__dir__}/expressir/errors"
  autoload :ValidationError, "#{__dir__}/expressir/errors"
  autoload :ManifestValidationError, "#{__dir__}/expressir/errors"
  autoload :SchemaValidationError, "#{__dir__}/expressir/errors"
  autoload :ReferentialIntegrityError, "#{__dir__}/expressir/errors"
  autoload :NoValidSchemaPathsError, "#{__dir__}/expressir/errors"
  autoload :ReceiptError, "#{__dir__}/expressir/errors"
  autoload :CommandError, "#{__dir__}/expressir/errors"
  autoload :PackageBuildError, "#{__dir__}/expressir/errors"
  autoload :PackageReadError, "#{__dir__}/expressir/errors"
  autoload :PackageExtractError, "#{__dir__}/expressir/errors"
  autoload :PackageValidationError, "#{__dir__}/expressir/errors"
  autoload :PackageListError, "#{__dir__}/expressir/errors"
  autoload :PackageSearchError, "#{__dir__}/expressir/errors"
  autoload :PackageTreeError, "#{__dir__}/expressir/errors"

  # Backward-compatible top-level VERSION constant.
  # Expressir::VERSION is a string, which Ruby autoload cannot lazy-load
  # (autoload only works for module/class constants). The actual value
  # lives in Expressir::Version::VERSION, autoloaded on first reference.
  # This const_missing triggers the autoload when Expressir::VERSION is
  # referenced, then caches the result.
  def self.const_missing(name)
    return Version::VERSION if name == :VERSION

    super
  end

  autoload :Benchmark, "#{__dir__}/expressir/benchmark"
  autoload :Scoreboard, "#{__dir__}/expressir/scoreboard"
  autoload :Coverage, "#{__dir__}/expressir/coverage"

  autoload :Express, "#{__dir__}/expressir/express"
  autoload :Model, "#{__dir__}/expressir/model"
  autoload :Commands, "#{__dir__}/expressir/commands"
  autoload :Changes, "#{__dir__}/expressir/changes"
  autoload :Eval, "#{__dir__}/expressir/eval"
  autoload :Conformance, "#{__dir__}/expressir/conformance"
  autoload :Oracle, "#{__dir__}/expressir/oracle"
  autoload :Package, "#{__dir__}/expressir/package"
  autoload :Manifest, "#{__dir__}/expressir/manifest"
  autoload :Profiles, "#{__dir__}/expressir/profiles"
  autoload :Eengine, "#{__dir__}/expressir/eengine"
  autoload :Interop, "#{__dir__}/expressir/interop"
  autoload :Lsp, "#{__dir__}/expressir/lsp"
  autoload :Mcp, "#{__dir__}/expressir/mcp"
  autoload :HttpApi, "#{__dir__}/expressir/http_api"
  autoload :SchemaManifest, "#{__dir__}/expressir/schema_manifest"
  autoload :SchemaManifestEntry, "#{__dir__}/expressir/schema_manifest_entry"

  # CLI is loaded last so that namespace autoloads are defined first
  # CLI uses Expressir::Commands::* which triggers autoload
  autoload :Cli, "#{__dir__}/expressir/cli"

  def self.root
    File.dirname(__dir__)
  end

  def self.root_path
    Expressir::Context.local(:root_path) { Pathname.new(Expressir.root) }
  end

  # Resolve every lazy autoload under Expressir in the main Ractor and
  # publish the registries workers read, so a worker Ractor never triggers
  # an autoload or writes class/module state.
  #
  # Call once in the main Ractor before spawning workers. No-op outside the
  # main Ractor; safe to repeat.
  #
  # @return [nil]
  def self.warm_for_ractors!
    return nil unless Expressir::Context.main?

    Expressir::Context.warm_autoloads(self)
    Expressir::Context.make_constants_shareable!(self)

    Lutaml.warm_for_ractors!
    Expressir::Context.warm_autoloads(Parsanol) if defined?(Parsanol)

    begin
      require "parsanol/native"
    rescue LoadError
      nil
    end
    begin
      require "parsanol/parg/artifact"
    rescue LoadError
      nil
    end
    begin
      require "digest"
      Digest::MD5
      Digest::SHA256
    rescue LoadError, StandardError
      nil
    end

    begin
      Expressir::Express::Grammar::Parser.native_available?
      Expressir::Express::Grammar::Parser.artifact_available?
    rescue StandardError, LoadError
      nil
    end

    # Force the registries' load-time population in the main Ractor.
    begin
      Expressir::Express::Formatter.format_registry
    rescue StandardError, LoadError
      nil
    end
    begin
      Expressir::Express::BuilderRegistry
    rescue StandardError, LoadError
      nil
    end
    begin
      Expressir::Config.refresh_shared_state!
    rescue StandardError, LoadError
      nil
    end

    nil
  end
end
