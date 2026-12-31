# frozen_string_literal: true

require "json"

module Expressir
  module Mcp
    # Shared argument resolution and validation for MCP tools: loads
    # schemas (source, path, paths), populations (Part 21 source/path or
    # P21 JSON interchange), XML settings and model wires, and raises
    # {ToolError} with a readable message on missing or malformed input.
    module Inputs
      module_function

      # Loads a schema model: an ExpFile for source/path, a Repository
      # for paths. With a prefix (e.g. "base", "schema") the prefixed
      # keys win and the unprefixed source/path/paths act as fallback
      # when no prefixed key is present.
      def schema_model(args, prefix: nil, skip_references: nil)
        source_key, path_key, paths_key = schema_keys(args, prefix)
        if args[source_key].is_a?(String)
          Expressir::Express::Parser.from_exp(
            args[source_key], skip_references: skip_references
          )
        elsif args[path_key].is_a?(String)
          path = existing_path(args[path_key], path_key)
          Expressir::Express::Parser.from_file(
            path, skip_references: skip_references
          )
        elsif args[paths_key].is_a?(Array) && !args[paths_key].empty?
          paths = args[paths_key]
          unless paths.all?(String)
            raise ToolError, "#{paths_key} must be an array of file paths"
          end

          missing = paths.reject { |path| File.file?(path) }
          unless missing.empty?
            raise ToolError, "file(s) not found: #{missing.join(', ')}"
          end

          Expressir::Express::Parser.from_files(
            paths, skip_references: skip_references
          )
        else
          raise ToolError,
                "provide #{source_key}, #{path_key} or #{paths_key}"
        end
      end

      # The schema source text (reads the file when a path key is given).
      def schema_source(args, prefix: nil)
        source_key, path_key, = schema_keys(args, prefix)
        if args[source_key].is_a?(String)
          args[source_key]
        elsif args[path_key].is_a?(String)
          File.read(existing_path(args[path_key], path_key))
        else
          raise ToolError, "provide #{source_key} or #{path_key}"
        end
      end

      # Source text plus the path label used for document paths: source
      # wins, with `path` as an optional document name; otherwise the
      # path file is read.
      def source_and_path(args, default_path: "document.exp")
        if args["source"].is_a?(String)
          label = args["path"].is_a?(String) ? args["path"] : default_path
          [args["source"], label]
        elsif args["path"].is_a?(String)
          path = existing_path(args["path"], "path")
          [File.read(path), path]
        else
          raise ToolError, "provide source or path"
        end
      end

      # Loads a Part 21 population from population_source (Part 21 text),
      # population_path (file) or population (P21 JSON interchange value
      # or JSON string).
      def population_model(args, required: true)
        if args["population_source"].is_a?(String)
          Expressir::P21::Parser.parse(args["population_source"])
        elsif args["population_path"].is_a?(String)
          path = existing_path(args["population_path"], "population_path")
          Expressir::P21::Parser.parse_file(path)
        elsif args.key?("population") && !args["population"].nil?
          population_from_interchange(args["population"])
        elsif required
          raise ToolError,
                "provide population_source, population_path or population"
        end
      end

      # The Part 21 text of a population input (population_source,
      # population_path, or an interchange object re-emitted by the
      # deterministic writer).
      def population_text(args)
        if args["population_source"].is_a?(String)
          args["population_source"]
        elsif args["population_path"].is_a?(String)
          path = existing_path(args["population_path"], "population_path")
          Expressir::P21::Parser.read_source(path)
        elsif args.key?("population") && !args["population"].nil?
          Expressir::P21::Writer.emit(population_from_interchange(args["population"]))
        else
          raise ToolError,
                "provide population_source, population_path or population"
        end
      end

      def population_from_interchange(value)
        case value
        when Hash
          unless value.key?("instances")
            raise ToolError,
                  "population object must be a Part 21 JSON interchange value " \
                  "(an object with 'instances')"
          end
          Expressir::P21::Json.population(value)
        when String
          if value.lstrip.start_with?("{")
            parsed = JSON.parse(value)
            population_from_interchange(parsed)
          else
            Expressir::P21::Parser.parse(value)
          end
        else
          raise ToolError,
                "population must be a Part 21 JSON interchange object or text"
        end
      rescue JSON::ParserError => e
        raise ToolError, "population JSON is invalid: #{e.message}"
      end

      # A string tool input or the contents of "<key>_path" (used for
      # `xml`/`xml_path` and `patch`/`patch_path`).
      def text_or_file(args, key)
        value = args[key]
        path_key = "#{key}_path"
        path = args[path_key]
        return value if value.is_a?(String)

        if path.is_a?(String)
          return File.read(existing_path(path, path_key))
        end

        raise ToolError, "provide #{key} or #{path_key}"
      end

      # A clause 10 P28 configuration parsed from `configuration` (XML
      # text) or `configuration_path`; nil when neither is present.
      def configuration(args)
        if args["configuration"].is_a?(String)
          Expressir::P28::Configuration.parse(args["configuration"])
        elsif args["configuration_path"].is_a?(String)
          path = existing_path(args["configuration_path"], "configuration_path")
          Expressir::P28::Configuration.parse(File.read(path))
        elsif args.key?("configuration") || args.key?("configuration_path")
          raise ToolError, "configuration must be a clause 10 XML string"
        end
      end

      def short_names(args)
        value = args["short_names"]
        return nil if value.nil?

        unless value.is_a?(Hash) &&
            value.all? { |key, item| key.is_a?(String) && item.is_a?(String) }
          raise ToolError,
                "short_names must be an object mapping short names to entity names"
        end
        value
      end

      def first_schema(model)
        schema = Array(model.schemas).compact.first
        raise ToolError, "no schema found in input" unless schema

        schema
      end

      def select_schema(model, id)
        return first_schema(model) if id.nil? || id.to_s.empty?

        schema = Array(model.schemas).compact.find do |item|
          item.id.to_s.casecmp?(id.to_s)
        end
        raise ToolError, "no schema '#{id}' in input" unless schema

        schema
      end

      def model_schemas(model)
        Array(model.schemas).compact
      end

      def bool(args, key, default)
        return default unless args.key?(key)

        value = args[key]
        unless [true, false].include?(value)
          raise ToolError, "#{key} must be a boolean"
        end

        value
      end

      def existing_path(path, key)
        unless File.file?(path)
          raise ToolError, "#{key} file not found: #{path}"
        end

        path
      end

      def schema_keys(args, prefix)
        if prefix
          keys = ["#{prefix}_source", "#{prefix}_path", "#{prefix}_paths"]
          return keys if keys.any? { |key| args.key?(key) }

          fallback = %w[source path paths]
          return fallback if fallback.any? { |key| args.key?(key) }

          return keys
        end
        %w[source path paths]
      end
    end
  end
end
