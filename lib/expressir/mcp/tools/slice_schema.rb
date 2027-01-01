# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `slice_schema`: the minimal declaration closure (slice) of a root
      # schema as short-form EXPRESS plus the dependency manifest.
      class SliceSchema < Tool
        KIND_ARGUMENTS = {
          "entities" => "entity",
          "types" => "type",
          "functions" => "function",
          "rules" => "rule",
          "procedures" => "procedure",
          "constants" => "constant",
          "subtype_constraints" => "subtype_constraint",
        }.freeze

        METADATA_FORMATS = %w[json dim none].freeze

        define(
          name: "slice_schema",
          description: "Extract the minimal declaration closure (slice) " \
                       "of a root schema for the requested roots (entities, " \
                       "types, functions, rules, procedures, constants or " \
                       "subtype constraints) as short-form EXPRESS with " \
                       "preserved remarks and interface aliases, plus a " \
                       "dependency manifest. The closure follows local " \
                       "declaration references and USE FROM / REFERENCE FROM " \
                       "interfaces; unused declarations and interface items " \
                       "are omitted. metadata='dim' adds an EXPRESS-G DIM 0.2 " \
                       "schema-level document of the sliced schemas.",
          schema: {
            "type" => "object",
            "properties" => {
              "source" => { "type" => "string",
                            "description" => "EXPRESS source text (alternative to path)" },
              "path" => { "type" => "string",
                          "description" => "Path to the root EXPRESS file" },
              "paths" => { "type" => "array", "items" => { "type" => "string" },
                           "description" => "Repository EXPRESS files (alternative to path)" },
              "manifest" => { "type" => "string",
                              "description" => "ELF schema manifest YAML defining where schemas live" },
              "stepmod" => { "type" => "string",
                             "description" => "STEPmod checkout root (directory-convention fallback)" },
              "schema" => { "type" => "string",
                            "description" => "Root schema id (default: the schema declared in path)" },
              "roots" => {
                "description" => "Root declarations: a name, a list of names, or a kind/name selection map",
                "oneOf" => [
                  { "type" => "string" },
                  { "type" => "array", "items" => { "type" => "string" } },
                  { "type" => "object" },
                ],
              },
              "entities" => { "type" => "array", "items" => { "type" => "string" },
                              "description" => "Root entity names" },
              "types" => { "type" => "array", "items" => { "type" => "string" },
                           "description" => "Root type names" },
              "functions" => { "type" => "array", "items" => { "type" => "string" },
                               "description" => "Root function names" },
              "rules" => { "type" => "array", "items" => { "type" => "string" },
                           "description" => "Root rule names" },
              "procedures" => { "type" => "array", "items" => { "type" => "string" },
                                "description" => "Root procedure names" },
              "constants" => { "type" => "array", "items" => { "type" => "string" },
                               "description" => "Root constant names" },
              "subtype_constraints" => { "type" => "array", "items" => { "type" => "string" },
                                         "description" => "Root subtype constraint names" },
              "strict" => { "type" => "boolean", "default" => false,
                            "description" => "Fail when included declarations contain unresolved references" },
              "metadata" => { "type" => "string", "enum" => METADATA_FORMATS,
                              "default" => "json",
                              "description" => "Include metadata: json (manifest, default), dim (adds DIM 0.2 document) or none" },
            },
            "anyOf" => [
              { "required" => ["source"] },
              { "required" => ["path"] },
              { "required" => ["paths"] },
            ],
          },
        )

        private

        def perform(args)
          metadata = metadata_format(args)
          ensure_input!(args)
          roots = roots_spec(args)
          strict = Inputs.bool(args, "strict", false)
          result = slice(args, roots, strict)
          result.to_h(metadata: metadata == "dim" ? "dim" : nil)
        rescue Expressir::Express::Slicer::Error, Thor::Error => e
          raise ToolError, e.message
        end

        def ensure_input!(args)
          has_paths = args["paths"].is_a?(Array) && !args["paths"].empty?
          return if args["source"].is_a?(String) || args["path"].is_a?(String) || has_paths

          raise ToolError, "provide source, path or paths"
        end

        def roots_spec(args)
          spec = []
          if args.key?("roots") && !args["roots"].nil?
            value = args["roots"]
            unless value.is_a?(String) || value.is_a?(Array) || value.is_a?(Hash)
              raise ToolError, "roots must be a string, array or kind map"
            end

            spec << value
          end
          KIND_ARGUMENTS.each do |argument, kind|
            next unless args.key?(argument) && !args[argument].nil?

            value = args[argument]
            unless value.is_a?(Array) && value.all?(String)
              raise ToolError, "#{argument} must be an array of declaration names"
            end

            spec << { kind => value }
          end
          raise ToolError, "provide roots, or a kind list (entities, types, functions, rules, procedures, constants, subtype_constraints)" if spec.empty?

          spec
        end

        def metadata_format(args)
          value = args["metadata"]
          return "json" if value.nil?
          unless value.is_a?(String) && METADATA_FORMATS.include?(value)
            raise ToolError, "metadata must be one of: #{METADATA_FORMATS.join(', ')}"
          end

          value
        end

        def slice(args, roots, strict)
          if args["path"].is_a?(String)
            path = Inputs.existing_path(args["path"], "path")
            Expressir::Express::Slicer.slice_file(
              path,
              roots: roots,
              manifest: string_option(args, "manifest"),
              stepmod: string_option(args, "stepmod"),
              schema: string_option(args, "schema"),
              strict: strict,
            )
          elsif args["source"].is_a?(String)
            repository = Expressir::Express::Parser.from_exp(
              args["source"], skip_references: true
            )
            root = select_root(repository, args)
            Expressir::Express::Slicer.slice(root, repository, roots: roots,
                                                               strict: strict)
          elsif args["paths"].is_a?(Array) && !args["paths"].empty?
            paths = args["paths"]
            unless paths.all?(String)
              raise ToolError, "paths must be an array of file paths"
            end

            missing = paths.reject { |path| File.file?(path) }
            unless missing.empty?
              raise ToolError, "file(s) not found: #{missing.join(', ')}"
            end

            repository = Expressir::Express::Parser.from_files(
              paths, skip_references: true
            )
            root = select_root(repository, args)
            Expressir::Express::Slicer.slice(root, repository, roots: roots,
                                                               strict: strict)
          else
            raise ToolError, "provide source, path or paths"
          end
        end

        def select_root(repository, args)
          if args["schema"].is_a?(String)
            Inputs.select_schema(repository, args["schema"])
          else
            Inputs.first_schema(repository)
          end
        end

        def string_option(args, key)
          value = args[key]
          return nil if value.nil?
          raise ToolError, "#{key} must be a string" unless value.is_a?(String)

          value
        end
      end
    end
  end
end
