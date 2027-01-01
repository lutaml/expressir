# frozen_string_literal: true

require "thor"

module Expressir
  module Commands
    # `expressir export-expressg-svg`: write an EXPRESS-G SVG diagram of
    # the first schema in PATH. The SVG is rendered by etassia from the
    # DIM 0.2 entity-level document (expressir#1057).
    class ExportExpressgSvg < Base
      def run(path)
        repository = Expressir::Express::Parser.from_file(path)
        schema = repository.schemas.first
        raise Thor::Error, "no schema in #{path}" unless schema

        document = Expressir::Interop::ExpressgSvg.from_schema(schema).render
        write(document)
      rescue Expressir::Interop::Expressg::Error => e
        raise Thor::Error, e.message
      end

      private

      def write(document)
        if options[:output]
          File.binwrite(options[:output], document)
          say "written to #{options[:output]}"
        else
          $stdout.write(document)
        end
      end
    end
  end
end
