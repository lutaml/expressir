# frozen_string_literal: true

require "json"
require "thor"

module Expressir
  module Commands
    # `expressir profile list|check` (#1069): thin CLI over the vertical
    # profile manifests under `profiles/` and Profiles::Runner.
    class Profile < Thor
      def self.exit_on_failure?
        true
      end

      desc "list", "List the available vertical profiles"
      method_option :format, type: :string, default: "text",
                             desc: "Output format: text or json"
      def list
        profiles = Expressir::Profiles.all
        case options[:format].to_s.downcase
        when "json"
          $stdout.write("#{JSON.pretty_generate(profiles.map { |p| list_entry(p) })}\n")
        when "text"
          profiles.each do |profile|
            say "#{profile.id}\t#{profile.title} (dialect #{profile.dialect})"
          end
        else
          raise Thor::Error,
                "unsupported format '#{options[:format]}' (expected: text, json)"
        end
      end

      desc "check NAME [SCHEMA...]",
           "Run a profile's checks over schema and Part 21 population files"
      long_desc <<~DESC
        Runs the checks declared by the profile manifest under profiles/:
        ISO 10303-11 rules via Checker, edition/deprecation dialect
        checks, Part 21 structural/semantic/typing validation, ISO
        10303-28 XSD/uos derivation, deterministic interop exports
        (JSON Schema, OWL, SHACL, JSON-LD context, P28 XSD) and the
        clause-cited validation receipt.

        Without SCHEMA arguments the profile's shipped sample fixtures
        are used. --corpus (or the profile's EXPRESSIR_*_CORPUS
        environment variable) adds a local corpus directory recursively.
        Exits 0 when every check passes or is skipped, and 1 otherwise.
      DESC
      method_option :format, type: :string, default: "text",
                             desc: "Report format: text or json"
      method_option :output, type: :string, aliases: "-o",
                             desc: "Write the report to this file instead of stdout"
      method_option :corpus, type: :string,
                             desc: "Optional local corpus directory (recursive .exp/.p21/.stp files)"
      method_option :artifact_dir, type: :string,
                                   desc: "Write the expected profile artifacts into this directory"
      def check(name, *paths)
        profile = load_profile(name)
        report = run_profile(profile, paths)
        emit(report.render(options[:format] || "text"))
        return if report.passed?

        summary = report.data["summary"]
        raise Thor::Error,
              "profile #{profile.id} check produced " \
              "#{summary['failed']} failed check(s)"
      end

      private

      def load_profile(name)
        Expressir::Profiles.load(name)
      rescue Expressir::InvalidOptionError => e
        raise Thor::Error, e.message
      end

      def run_profile(profile, paths)
        Expressir::Profiles::Runner.new(
          profile,
          paths: paths,
          corpus: options[:corpus],
          artifact_dir: options[:artifact_dir],
        ).run
      rescue Expressir::Error => e
        raise Thor::Error, e.message
      end

      def emit(document)
        if options[:output]
          File.write(options[:output], document)
          say "report written to #{options[:output]}"
        else
          $stdout.write(document)
        end
      end

      def list_entry(profile)
        {
          "id" => profile.id,
          "title" => profile.title,
          "dialect" => profile.dialect,
          "standards" => profile.standard_ids,
          "checks" => profile.check_ids,
          "boundaries" => profile.boundaries,
        }
      end
    end
  end
end
