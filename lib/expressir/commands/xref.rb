# frozen_string_literal: true

require "json"
require "thor"

module Expressir
  module Commands
    # `expressir xref SCHEMA POPULATION` (eengine `--xref` parity): render
    # the cross-reference report over an EXPRESS schema and a Part 21
    # population.
    #
    # Formats:
    #   eengine (default) — the eengine report body (the MCP `xref`
    #                       report, rendered by the native core when
    #                       available)
    #   human / text      — the readable per-instance summary
    #   json              — structured report data
    #
    # The schema's interface closure is resolved (same-dir by default, or
    # --manifest / --stepmod) so attribute chains of interfaced entities
    # are included. Output goes to stdout unless --output is given.
    class Xref < Base
      FORMATS = %w[eengine human text json].freeze

      def run(schema_path, population_path)
        @schema_path = schema_path
        ensure_file!(schema_path, label: "schema file")
        ensure_file!(population_path, label: "population file")
        dialect_option
        format = resolve_format
        schema_source = closure_schema_source
        population_source = Expressir::P21::Parser.read_source(population_path)
        content = render(format, schema_source, population_source)
        write_output(content)
      rescue Expressir::Error, Expressir::Express::Error::ExpressError => e
        raise Thor::Error, "expressir: #{e.message}"
      end

      private

      def resolve_format
        raw = options[:format]
        format = raw.nil? || raw.to_s.empty? ? "eengine" : raw.to_s.downcase
        unless FORMATS.include?(format)
          raise Thor::Error,
                "format must be one of: #{FORMATS.join(', ')} (got '#{raw}')"
        end
        format
      end

      # The schema text handed to the xref engine: the root file alone
      # when it has no external interfaces, otherwise the resolved
      # closure files concatenated in closure order (root first).
      def closure_schema_source
        paths = ParityInputs.closure_paths(
          @schema_path,
          manifest: options[:manifest],
          stepmod: options[:stepmod],
        )
        source = if paths.size == 1
                   File.read(paths.first)
                 else
                   paths.map { |path| File.read(path) }.join("\n")
                 end
        unless ParityInputs.strip_remarks(source).match?(/\bSCHEMA\s+\w+/i)
          raise Thor::Error, "expressir: no schema in #{@schema_path}"
        end

        source
      end

      def render(format, schema_source, population_source)
        case format
        when "eengine"
          report, = Expressir::Mcp::Xref.report(schema_source, population_source)
          report
        when "human", "text"
          model = Expressir::Express::Parser.from_exp(schema_source)
          population = Expressir::P21::Parser.parse(population_source)
          Expressir::Mcp::Xref.human_report(model, population)
        when "json"
          structure = Expressir::Mcp::Xref.structure(schema_source,
                                                     population_source)
          "#{JSON.pretty_generate(structure)}\n"
        end
      rescue Thor::Error
        raise
      rescue StandardError => e
        raise Thor::Error, "expressir: xref failed: #{e.message}"
      end
    end
  end
end
