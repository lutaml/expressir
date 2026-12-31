# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `remarks`: scan EXPRESS source for tail and embedded remarks.
      class Remarks < Tool
        define(
          name: "remarks",
          description: "Scan EXPRESS source (or a file path) for remarks: " \
                       "position/end_position byte offsets, line number, text, " \
                       "tag and format (embedded/tail annotations when " \
                       "annotations=true). Uses the native scanner when " \
                       "available and the Ruby scanner otherwise.",
          schema: {
            "type" => "object",
            "properties" => {
              "source" => { "type" => "string",
                            "description" => "EXPRESS source text (alternative to path)" },
              "path" => { "type" => "string",
                          "description" => "Path to an EXPRESS file (alternative to source)" },
              "annotations" => { "type" => "boolean", "default" => false,
                                 "description" => "Recognize EXPRESSdoc annotations" },
            },
            "anyOf" => [
              { "required" => ["source"] },
              { "required" => ["path"] },
            ],
          },
        )

        private

        def perform(args)
          source, = Inputs.source_and_path(args)
          annotations = Inputs.bool(args, "annotations", false)
          remarks = scan(source, annotations)
          rows = remarks.map do |remark|
            {
              "position" => remark.position,
              "end_position" => remark.end_position,
              "line" => remark.line,
              "text" => remark.text,
              "tag" => remark.tag,
              "format" => remark.format.to_s,
            }
          end
          { "count" => rows.size, "remarks" => rows }
        end

        def scan(source, annotations)
          core = Expressir::Express::Core
          if core.bind?(:scan_remarks)
            core.scan_remarks(source, annotations: annotations)
          else
            Expressir::Express::RemarkScanner.new(
              source, annotations: annotations
            ).scan
          end
        end
      end
    end
  end
end
