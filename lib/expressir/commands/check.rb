require "json"

module Expressir
  module Commands
    # `validate check` — semantic checks modeled on eeng check-p11 note
    # subset (expressir#282). Exits 1 when any :error notes are emitted.
    # Loads the interface closure of each input file so USE FROM targets
    # are visible — matches Concatenator/Shtolo expectations.
    #
    # Report formats (--format, or the legacy --json flag):
    # - text (default): one "[severity] id: message" line per note
    # - json: {valid, errors, warnings}
    # - sarif: SARIF 2.1.0 (CheckSarif), for code scanning / CI
    class Check < Base
      FORMATS = %w[text json sarif].freeze

      def run(*paths)
        format = report_format

        files = Array(paths).flat_map do |p|
          if File.directory?(p)
            Dir["#{p}/**/*.exp"]
          else
            ParityInputs.closure_paths(
              p, manifest: options[:manifest], stepmod: options[:stepmod]
            ).select { |f| File.exist?(f) }
          end
        end.uniq
        repository = Expressir::Express::Parser.from_files(files)
        # A file that failed to parse is a nil entry: it must fail the run,
        # not pass silently as a "clean" schema (#413).
        failed = repository.files.count(&:nil?)
        if failed.positive?
          raise Thor::Error, "#{failed} file(s) failed to parse"
        end

        result = Expressir::Express::Checker.new(
          repository, dialect: options[:dialect]
        ).check

        document = render(result, repository, format)
        emit(document, format)

        return if result.valid?

        raise Thor::Error, "schema check produced #{result.errors.size} error(s)"
      end

      private

      def report_format
        requested = options[:format]&.to_s&.downcase
        if requested && !FORMATS.include?(requested)
          raise Thor::Error,
                "unsupported format '#{options[:format]}' " \
                "(expected: #{FORMATS.join(', ')})"
        end
        if options[:json] && requested && requested != "json"
          raise Thor::Error, "cannot combine --json with --format #{requested}"
        end

        requested || (options[:json] ? "json" : "text")
      end

      def render(result, repository, format)
        case format
        when "json"
          JSON.generate(
            valid: result.valid?,
            errors: serialize(result.errors),
            warnings: serialize(result.warnings),
          )
        when "sarif"
          JSON.pretty_generate(
            Expressir::Express::CheckSarif.new(repository, result.notes).to_h,
          )
        else
          text_report(result)
        end
      end

      def text_report(result)
        lines = result.notes.map do |n|
          "[#{n.severity}] #{n.id}: #{n.message}"
        end
        lines << "#{result.errors.size} error(s), " \
                 "#{result.warnings.size} warning(s)"
        lines.join("\n")
      end

      def emit(document, format)
        output = options[:output]
        if output
          File.write(output, "#{document}\n")
          say "#{format_label(format)} report written to #{output}"
        else
          say document
        end
      end

      def format_label(format)
        { "sarif" => "SARIF", "json" => "JSON" }.fetch(format, format.capitalize)
      end

      def serialize(notes)
        notes.map do |n|
          { id: n.id.to_s, severity: n.severity.to_s, schema: n.schema,
            message: n.message }
        end
      end
    end
  end
end
