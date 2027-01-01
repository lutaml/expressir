# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `check`: the Expressir semantic checker (eeng check-p11 note
      # subset plus expression type checks and edition dialect notes).
      class Check < Tool
        DIALECTS = %w[1994 2004].freeze
        FORMATS = %w[json sarif].freeze

        define(
          name: "check",
          description: "Run the Expressir semantic checker over EXPRESS source, " \
                       "a path or a list of paths (eeng check-p11 notes, expression " \
                       "type checks and dialect diagnostics). Returns clause-cited " \
                       "findings: valid flag, errors, warnings and all notes. " \
                       "format 'sarif' returns a deterministic SARIF 2.1.0 report " \
                       "for code scanning instead. dialect ('1994' or '2004') adds " \
                       "edition diagnostics. manifest/stepmod resolve the interface " \
                       "closure of path.",
          schema: {
            "type" => "object",
            "properties" => {
              "source" => { "type" => "string",
                            "description" => "EXPRESS source text (alternative to path)" },
              "path" => { "type" => "string",
                          "description" => "Path to an EXPRESS file (alternative to source)" },
              "paths" => {
                "type" => "array",
                "items" => { "type" => "string" },
                "description" => "Paths to one or more EXPRESS files parsed as one repository",
              },
              "dialect" => {
                "type" => "string",
                "enum" => DIALECTS,
                "description" => "ISO 10303-11 edition for dialect diagnostics",
              },
              "manifest" => { "type" => "string",
                              "description" => "ELF schema manifest YAML resolving the interface closure of path" },
              "stepmod" => { "type" => "string",
                             "description" => "STEPmod checkout root for closure resolution of path" },
              "format" => {
                "type" => "string",
                "enum" => FORMATS,
                "description" => "Report format: json (default; valid/errors/warnings/notes) or sarif (SARIF 2.1.0)",
              },
              "artifact_path" => {
                "type" => "string",
                "description" => "Document path recorded as the SARIF artifactLocation URI for inline source (format sarif only; a label, no file is read; defaults to <schema id>.exp)",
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
          format = report_format(args)
          artifact_path = artifact_path(args, format)
          model = load_model(args)
          checker = Expressir::Express::Checker.new(
            model, dialect: dialect(args)
          ).check
          return sarif_report(args, model, checker, artifact_path) if format == "sarif"

          notes = checker.notes.map { |note| serialize_note(note) }
          {
            "valid" => checker.valid?,
            "errors" => checker.errors.map { |note| serialize_note(note) },
            "warnings" => checker.warnings.map { |note| serialize_note(note) },
            "notes" => notes,
          }
        end

        def report_format(args)
          value = args["format"]
          return "json" if value.nil?
          unless FORMATS.include?(value.to_s)
            raise ToolError,
                  "format must be one of: #{FORMATS.join(', ')}"
          end

          value.to_s
        end

        def artifact_path(args, format)
          value = args["artifact_path"]
          return nil if value.nil?
          unless value.is_a?(String) && !value.empty?
            raise ToolError, "artifact_path must be a non-empty string"
          end
          unless format == "sarif"
            raise ToolError, "artifact_path requires format sarif"
          end
          unless args["source"].is_a?(String)
            raise ToolError, "artifact_path requires source"
          end

          value
        end

        def sarif_report(args, model, checker, artifact_path)
          inline_source = args["source"].is_a?(String) ? args["source"] : nil
          Expressir::Express::CheckSarif.new(
            model, checker.notes, inline_source: inline_source,
                                  artifact_path: artifact_path
          ).to_h
        end

        def load_model(args)
          if args["path"].is_a?(String) && (args["manifest"] || args["stepmod"])
            closure_model(args)
          else
            Inputs.schema_model(args)
          end
        end

        def closure_model(args)
          files = Expressir::Commands::ParityInputs.closure_paths(
            args["path"], manifest: args["manifest"], stepmod: args["stepmod"]
          )
          Expressir::Express::Parser.from_files(files)
        rescue Thor::Error => e
          raise ToolError, e.message
        end

        def dialect(args)
          value = args["dialect"]
          return nil if value.nil?
          unless DIALECTS.include?(value.to_s)
            raise ToolError, "dialect must be one of: #{DIALECTS.join(', ')}"
          end

          value.to_s
        end

        def serialize_note(note)
          {
            "id" => note.id.to_s,
            "severity" => note.severity.to_s,
            "schema" => note.schema,
            "message" => note.message,
          }
        end
      end
    end
  end
end
