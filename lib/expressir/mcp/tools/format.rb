# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `format`: the Expressir formatter over source, a path or a model
      # wire, with the no_remarks / keep_untagged_remarks options.
      class Format < Tool
        define(
          name: "format",
          description: "Format an EXPRESS schema through the Expressir formatter. " \
                       "Accepts source, a file path or a model wire (the wire " \
                       "returned by parse_schema format=wire). no_remarks " \
                       "suppresses remark blocks; keep_untagged_remarks keeps " \
                       "untagged comments when no_remarks is set.",
          schema: {
            "type" => "object",
            "properties" => {
              "source" => { "type" => "string",
                            "description" => "EXPRESS source text (alternative to path)" },
              "path" => { "type" => "string",
                          "description" => "Path to an EXPRESS file (alternative to source)" },
              "wire" => {
                "type" => %w[object string],
                "description" => "Model wire (ExpFile, Repository or Schema hash) as an object or JSON string",
              },
              "no_remarks" => { "type" => "boolean", "default" => false,
                                "description" => "Suppress remark and description blocks" },
              "keep_untagged_remarks" => {
                "type" => "boolean",
                "default" => false,
                "description" => "Keep untagged comments when no_remarks is set",
              },
            },
            "anyOf" => [
              { "required" => ["source"] },
              { "required" => ["path"] },
              { "required" => ["wire"] },
            ],
          },
        )

        private

        def perform(args)
          no_remarks = Inputs.bool(args, "no_remarks", false)
          keep_untagged = Inputs.bool(args, "keep_untagged_remarks", false)
          text = if args.key?("source") || args.key?("path")
                   format_model(args, no_remarks, keep_untagged)
                 elsif args.key?("wire")
                   format_wire(args["wire"], no_remarks, keep_untagged)
                 else
                   raise ToolError, "provide source, path or wire"
                 end
          {
            "format" => "express",
            "text" => text,
            "no_remarks" => no_remarks,
            "keep_untagged_remarks" => keep_untagged,
          }
        end

        def format_model(args, no_remarks, keep_untagged)
          model = Inputs.schema_model(args)
          formatter(no_remarks, keep_untagged).format(model)
        end

        def formatter(no_remarks, keep_untagged)
          Expressir::Express::Formatter.new(
            no_remarks: no_remarks, keep_untagged_remarks: keep_untagged,
          )
        end

        def format_wire(value, no_remarks, keep_untagged)
          wire = parse_wire(value)
          core = Expressir::Express::Core
          if core.bind?(:format_model_hash)
            return core.format_model_hash(
              wire, no_remarks: no_remarks,
                    keep_untagged_remarks: keep_untagged
            )
          end
          formatter(no_remarks, keep_untagged).format(hydrate(wire))
        end

        def parse_wire(value)
          wire = value.is_a?(String) ? JSON.parse(value) : value
          raise ToolError, "wire must be a JSON object" unless wire.is_a?(Hash)

          wire
        rescue JSON::ParserError => e
          raise ToolError, "wire is not valid JSON: #{e.message}"
        end

        def hydrate(wire)
          if wire["files"].is_a?(Array)
            model = Expressir::Model::Repository.from_hash(wire)
            model.files.each(&:wire_parents)
            model
          elsif wire["schemas"].is_a?(Array) ||
              wire["_class"].to_s.include?("ExpFile")
            model = Expressir::Model::ExpFile.from_hash(wire)
            model.wire_parents
            model
          else
            Expressir::Model::Declarations::Schema.from_hash(wire)
          end
        end
      end
    end
  end
end
