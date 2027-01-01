# frozen_string_literal: true

require "json"

module Expressir
  module Commands
    # `expressir migrate PATH` — ISO 10303-11 edition migration
    # (1994 <-> 2004) backed by Express::DialectMigration.
    #
    # Writes the migrated EXPRESS to --output or stdout (or a JSON report
    # with --format json) and emits diagnostics to stderr. Exits non-zero
    # when an unsupported construct leaves the migration incomplete.
    class Migrate < Base
      FORMATS = %w[express json].freeze

      def run(path)
        from = dialect_option(:from)
        to = dialect_option(:to)
        format = output_format
        unless File.file?(path)
          raise Thor::Error, "file not found: #{path}"
        end

        repository = Expressir::Express::Parser.from_file(path)
        result = Expressir::Express::DialectMigration.migrate(
          repository, from: from, to: to
        )
        emit(result, format)
        return if result.complete?

        raise Thor::Error,
              "migration incomplete: #{result.errors.size} unsupported " \
              "construct(s); see diagnostics"
      end

      private

      def dialect_option(key)
        value = options[key]
        if value.nil? || value.to_s.empty?
          raise Thor::Error, "missing --#{key} (expected 1994 or 2004)"
        end

        Expressir::Express::Dialect.normalize(value)
      rescue Expressir::InvalidOptionError => e
        raise Thor::Error, e.message
      end

      def output_format
        requested = (options[:format] || "express").to_s.downcase
        unless FORMATS.include?(requested)
          raise Thor::Error,
                "unsupported format '#{options[:format]}' " \
                "(expected: #{FORMATS.join(', ')})"
        end
        requested
      end

      def emit(result, format)
        document = if format == "json"
                     "#{JSON.pretty_generate(result.to_h)}\n"
                   else
                     result.text
                   end
        if options[:output]
          File.write(options[:output], document)
          say "#{label(format)} written to #{options[:output]}"
        else
          $stdout.write(document)
        end
        return if format == "json"

        result.diagnostics.each do |diagnostic|
          warn(format_diagnostic(diagnostic))
        end
      end

      def label(format)
        format == "json" ? "migration report" : "migrated schema"
      end

      def format_diagnostic(diagnostic)
        "[#{diagnostic.severity}] #{diagnostic.id} " \
          "(#{diagnostic.clause}): #{diagnostic.message}"
      end
    end
  end
end
