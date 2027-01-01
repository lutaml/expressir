# frozen_string_literal: true

module Expressir
  module Commands
    # `expressir export-shacl`: write the SHACL 1.0 shapes graph of
    # the first schema in PATH, its JSON-LD serialization, or the
    # JSON-LD `@context` document.
    class ExportShacl < Base
      FORMATS = %w[turtle jsonld context].freeze

      def run(path)
        format = (options[:format] || "turtle").to_s.downcase
        unless FORMATS.include?(format)
          raise Thor::Error,
                "unsupported format '#{options[:format]}' " \
                "(expected: #{FORMATS.join(', ')})"
        end

        repository = Expressir::Express::Parser.from_file(path)
        schema = repository.schemas.first
        raise Thor::Error, "no schema in #{path}" unless schema

        document = render(schema, format)
        if options[:output]
          File.write(options[:output], document)
          say "written to #{options[:output]}"
        else
          $stdout.write(document)
        end
      end

      private

      def render(schema, format)
        case format
        when "jsonld"
          Expressir::Interop::Shacl.export_jsonld(
            schema, base_iri: options[:base_iri]
          )
        when "context"
          Expressir::Interop::Shacl.export_context(
            schema, base_iri: options[:base_iri]
          )
        else
          Expressir::Interop::Shacl.export(
            schema, base_iri: options[:base_iri]
          )
        end
      end
    end
  end
end
