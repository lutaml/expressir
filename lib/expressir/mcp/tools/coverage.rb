# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `coverage`: documentation coverage of schema entities.
      class Coverage < Tool
        define(
          name: "coverage",
          description: "Compute EXPRESS documentation coverage for an EXPRESS " \
                       "source, a file or a directory of .exp files: overall " \
                       "totals, per-file documented/undocumented entities and " \
                       "coverage percentage. skip_types excludes declaration " \
                       "types (e.g. ['CONSTANT', 'TYPE']).",
          schema: {
            "type" => "object",
            "properties" => {
              "source" => { "type" => "string",
                            "description" => "EXPRESS source text (alternative to path)" },
              "path" => { "type" => "string",
                          "description" => "Path to an EXPRESS file or a directory of .exp files" },
              "paths" => {
                "type" => "array",
                "items" => { "type" => "string" },
                "description" => "Paths of EXPRESS files to include in one report",
              },
              "skip_types" => {
                "type" => "array",
                "items" => { "type" => "string" },
                "default" => [],
                "description" => "Declaration types excluded from coverage (e.g. CONSTANT, TYPE)",
              },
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
          skip_types = args["skip_types"] || []
          unless skip_types.is_a?(Array) && skip_types.all?(String)
            raise ToolError, "skip_types must be an array of strings"
          end

          report_for(args, skip_types).to_h
        end

        def report_for(args, skip_types)
          if args["source"].is_a?(String)
            model = Expressir::Express::Parser.from_exp(args["source"])
            Inputs.model_schemas(model).each { |schema| schema.file ||= "(source)" }
            Expressir::Coverage::Report.new(model, skip_types)
          elsif args["paths"].is_a?(Array) && !args["paths"].empty?
            files = expand_paths(args["paths"])
            Expressir::Coverage::Report.from_repository(
              Expressir::Express::Parser.from_files(files), skip_types
            )
          elsif args["path"].is_a?(String)
            path = args["path"]
            if File.directory?(path)
              directory_report(path, skip_types)
            else
              path = Inputs.existing_path(path, "path")
              Expressir::Coverage::Report.from_file(path, skip_types)
            end
          else
            raise ToolError, "provide source, path or paths"
          end
        end

        def directory_report(path, skip_types)
          files = Dir.glob(File.join(path, "**", "*.exp"))
          if files.empty?
            raise ToolError, "no EXPRESS files found under #{path}"
          end

          Expressir::Coverage::Report.from_repository(
            Expressir::Express::Parser.from_files(files), skip_types
          )
        end

        def expand_paths(paths)
          unless paths.all?(String)
            raise ToolError, "paths must be an array of file paths"
          end

          expanded = paths.flat_map do |path|
            if File.directory?(path)
              Dir.glob(File.join(path, "**", "*.exp"))
            else
              [Inputs.existing_path(path, "paths")]
            end
          end
          raise ToolError, "no EXPRESS files found in paths" if expanded.empty?

          expanded
        end
      end
    end
  end
end
