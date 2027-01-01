# frozen_string_literal: true

require "thor"

module Expressir
  module Commands
    # `expressir list` (eengine `--list` parity): list the declarations of
    # the EXPRESS schema at PATH — the file plus its interface closure
    # (same-dir by default, or --manifest / --stepmod).
    #
    # The default text output is eengine's declaration listing: sorted
    # SCHEMA blocks with per-kind counts, interfaces, constants and
    # schema-qualified declaration names (nested function/procedure
    # declarations included). `--xml-output` emits the eengine
    # `<concatenated_express_file_content_list>` SMRL index XML instead;
    # `--mode arm_*` applies eengine's ARM entity-name casing there.
    class List < Base
      MODES = %w[arm_shortform arm_longform arm_concatenated
                 mim_shortform mim_longform mim_concatenated resource].freeze
      MODE_ALIASES = %w[arm mim].freeze

      def run(path)
        @path = path
        ensure_file!(path)
        unless ParityInputs.schema_declared?(path)
          raise Thor::Error, "expressir: no schema in #{path}"
        end

        dialect_option
        repository = ParityInputs.closure_repository(
          path,
          manifest: options[:manifest],
          stepmod: options[:stepmod],
          dialect: options[:dialect],
        )
        schemas = select_schemas(repository)
        write_output(render(schemas))
      rescue Expressir::Error, Expressir::Express::Error::ExpressError => e
        raise Thor::Error, "expressir: #{e.message}"
      end

      private

      def select_schemas(repository)
        schemas = Array(repository.schemas).compact
        if schemas.empty?
          raise Thor::Error, "expressir: no schema in #{@path}"
        end

        name = options[:schema]
        return schemas if name.nil? || name.to_s.empty?

        selected = schemas.select { |schema| schema.id.to_s.casecmp?(name.to_s) }
        return selected unless selected.empty?

        raise Thor::Error,
              "expressir: no schema '#{name}' in #{@path} " \
              "(available: #{ParityInputs.schema_ids(schemas)})"
      end

      def render(schemas)
        mode = listing_mode
        if options[:xml_output]
          Expressir::Express::Listing.smrl_xml(schemas, source: @path, mode: mode)
        else
          Expressir::Express::Listing.list(schemas)
        end
      end

      # eengine's mode names select ARM entity casing in the XML index;
      # everything else (mim_*, resource) downcases.
      def listing_mode
        raw = options[:mode]
        return :resource if raw.nil? || raw.to_s.empty?

        value = raw.to_s.downcase
        valid = MODES + MODE_ALIASES
        unless valid.include?(value)
          raise Thor::Error,
                "mode must be one of: #{valid.join(', ')} (got '#{raw}')"
        end
        value.start_with?("arm") ? :arm : :resource
      end
    end
  end
end
