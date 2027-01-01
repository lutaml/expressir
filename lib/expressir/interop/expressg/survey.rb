# frozen_string_literal: true

module Expressir
  module Interop
    module Expressg
      # Read-only survey over a schema tree's `__expressg` remark blocks —
      # the iso-10303 regeneration dry run (expressir#1057). It reads the
      # raw remark blocks without parsing whole schemas and tallies the
      # PagePlan diagnostics plus the referenced `image::` paths.
      class Survey
        BLOCK_PATTERN = /\(\*"([^"]*__expressg)"(.*?)\*\)/m
        SCHEMA_PATTERN = /^\s*SCHEMA\s+([A-Za-z_][A-Za-z0-9_]*)/i
        DIAGNOSTIC_CODES = %i[
          missing_image non_contiguous_ordinals duplicate_ordinal
          malformed_target unknown_schema missing_svgmap malformed_svgmap_line
          empty_svgmap
        ].freeze

        attr_reader :root

        def initialize(root:)
          @root = root
        end

        def files
          @files ||= Dir.glob(File.join(root, "**", "*.exp"))
        end

        # Schema ids declared anywhere in the tree: the known-schema set
        # svgmap targets are checked against.
        def known_schema_ids
          @known_schema_ids ||= begin
            ids = {}
            files.each do |path|
              File.read(path).scan(SCHEMA_PATTERN) do |match|
                ids[match[0].downcase] = match[0]
              end
            end
            ids.values.uniq
          end
        end

        def run
          reset_tallies
          files.each do |path|
            text = File.read(path)
            blocks = text.scan(BLOCK_PATTERN)
            next if blocks.empty?

            @totals["files_with_blocks"] += 1
            blocks.each { |tag, body| survey_block(path, tag, body) }
          end

          {
            "root" => root,
            "files" => @totals["files"],
            "files_with_blocks" => @totals["files_with_blocks"],
            "blocks" => @totals["blocks"],
            "hotspots" => @totals["hotspots"],
            "plain_blocks" => @totals["plain_blocks"],
            "images" => @images,
            "svg_files" => Dir.glob(File.join(root, "**", "*.svg")).length,
            "diagnostics" => DIAGNOSTIC_CODES.to_h { |code| [code.to_s, @tally[code]] },
            "other_diagnostics" => @tally.except(*DIAGNOSTIC_CODES)
              .transform_keys(&:to_s),
            "flagged" => @flagged,
            "roundtrip_failures" => @roundtrip_failures,
          }
        end

        private

        def reset_tallies
          @tally = Hash.new(0)
          @totals = {
            "files" => files.length,
            "files_with_blocks" => 0,
            "blocks" => 0,
            "hotspots" => 0,
            "plain_blocks" => 0,
          }
          @images = { "referenced" => 0, "present" => 0, "missing" => 0 }
          @seen_images = {}
          @flagged = []
          @roundtrip_failures = []
        end

        def survey_block(path, tag, body)
          schema_id = tag.split(".").first
          plan = PagePlan.from_remarks(
            schema_id: schema_id, remarks: [body.strip],
            base_dir: File.dirname(path), known_schemas: known_schema_ids
          )
          plan.diagrams.each { |diagram| survey_diagram(path, schema_id, diagram) }
        end

        def survey_diagram(path, schema_id, diagram)
          @totals["blocks"] += 1
          @totals["hotspots"] += diagram.occurrences.length
          @totals["plain_blocks"] += 1 unless diagram.has_svgmap
          count_image(path, diagram)
          check_roundtrip(path, schema_id, diagram)
          diagram.diagnostics.map(&:code).uniq.each do |code|
            @tally[code] += 1
          end
          diagram.diagnostics.each do |diagnostic|
            @flagged << diagnostic_record(path, diagnostic)
          end
        end

        def count_image(path, diagram)
          return if diagram.image.nil?

          target = File.expand_path(diagram.image, File.dirname(path))
          return if @seen_images.key?(target)

          @seen_images[target] = true
          @images["referenced"] += 1
          @images[File.exist?(target) ? "present" : "missing"] += 1
        end

        def check_roundtrip(path, schema_id, diagram)
          reparsed = PagePlan.from_remarks(
            schema_id: schema_id, remarks: [diagram.to_remark],
            base_dir: nil, known_schemas: nil
          ).diagrams.first
          return if reparsed &&
            reparsed.image == diagram.image &&
            reparsed.ordinals == diagram.ordinals &&
            reparsed.occurrences.map(&:target) == diagram.occurrences.map(&:target)

          @roundtrip_failures << {
            "file" => relative_path(path), "anchor" => diagram.anchor
          }
        end

        def diagnostic_record(path, diagnostic)
          {
            "code" => diagnostic.code.to_s,
            "schema_id" => diagnostic.schema_id,
            "anchor" => diagnostic.anchor,
            "message" => diagnostic.message,
            "details" => diagnostic.details,
            "file" => relative_path(path),
          }
        end

        def relative_path(path)
          prefix = root.end_with?(File::SEPARATOR) ? root : "#{root}#{File::SEPARATOR}"
          path.start_with?(prefix) ? path.delete_prefix(prefix) : path
        end
      end
    end
  end
end
