# frozen_string_literal: true

require "json"
require "thor"

module Expressir
  module Commands
    # `slice` — extracts the minimal declaration closure (expressir#1101)
    # of a root schema as short-form EXPRESS, narrowed to the requested
    # root declarations and their transitive local/interface dependencies.
    # Optional JSON dependency manifest or DIM 0.2 metadata can be written
    # alongside.
    class Slice < Base
      FORMATS = %w[express json].freeze
      METADATA_FORMATS = %w[json dim].freeze

      def run(path)
        validate_options!
        roots_spec, schema = selection
        result = Expressir::Express::Slicer.slice_file(
          path,
          roots: roots_spec,
          manifest: options[:manifest],
          stepmod: options[:stepmod],
          schema: schema,
          strict: options[:strict] == true,
        )
        emit_unresolved_warnings(result)
        emit_output(result)
        emit_metadata(result)
      rescue Expressir::Express::Slicer::Error => e
        raise Thor::Error, e.message
      end

      private

      def validate_options!
        format = (options[:format] || "express").to_s
        unless FORMATS.include?(format)
          raise Thor::Error,
                "format must be one of: #{FORMATS.join(', ')}"
        end

        metadata_format = (options[:metadata_format] || "json").to_s
        unless METADATA_FORMATS.include?(metadata_format)
          raise Thor::Error,
                "metadata format must be one of: " \
                "#{METADATA_FORMATS.join(', ')}"
        end

        return if options[:roots] || options[:select]

        raise Thor::Error,
              "provide --roots NAME[,NAME...] or --select FILE"
      end

      def selection
        roots = []
        schema = string_option(:schema)
        if options[:roots]
          names = options[:roots].to_s.split(",").map(&:strip).reject(&:empty?)
          if names.empty?
            raise Thor::Error, "--roots requires at least one declaration name"
          end

          roots.concat(names)
        end
        if options[:select]
          data = Expressir::Express::Slicer.selection_from_file(options[:select])
          if data.is_a?(Hash)
            schema ||= selection_schema(data)
          end
          roots << data
        end
        [roots, schema]
      end

      def selection_schema(data)
        pair = data.find { |key, _| key.to_s.casecmp?("schema") }
        pair && pair[1]
      end

      def emit_output(result)
        if output_format == "json"
          json = JSON.pretty_generate(result.to_h(metadata: metadata_requested? ? metadata_format : nil))
          write_text(json)
        else
          write_text(result.express_text, label: "Schema slice")
        end
      end

      def emit_metadata(result)
        return unless metadata_requested?

        path = options[:metadata]
        text = if metadata_format == "dim"
                 result.dim_json
               else
                 result.manifest_json
               end
        File.write(path, "#{text}\n")
        label = metadata_format == "dim" ? "DIM metadata" : "Dependency manifest"
        say "#{label} written to #{path}"
      end

      def write_text(text, label: "Slice document")
        if options[:output]
          File.write(options[:output], text)
          say "#{label} written to #{options[:output]}"
        else
          $stdout.write(text)
        end
      end

      def emit_unresolved_warnings(result)
        Array(result.manifest["unresolved"]).each do |entry|
          warn "expressir: unresolved #{entry['context']} reference " \
               "'#{entry['reference']}' in " \
               "#{entry['schema']}.#{entry['declaration']}"
        end
        Array(result.manifest["missing_schemas"]).each do |name|
          warn "expressir: interface schema '#{name}' not found in closure"
        end
      end

      def output_format
        (options[:format] || "express").to_s
      end

      def metadata_format
        (options[:metadata_format] || "json").to_s
      end

      def metadata_requested?
        !options[:metadata].nil? && !options[:metadata].to_s.empty?
      end

      def string_option(key)
        value = options[key]
        return nil if value.nil? || value.to_s.empty?

        value.to_s
      end
    end
  end
end
