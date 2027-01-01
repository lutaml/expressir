# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "yaml"

module Expressir
  module Interop
    module Expressg
      # Corpus regeneration and dry-run check for the iso-10303
      # `__expressg` remark plans (expressir#1057, #1091).
      #
      # For every target schema file the corpus parses the EXPRESS
      # model, builds the PagePlan and page-level DIM 0.2 documents,
      # validates every document, optionally renders it through the
      # etassia DIM 0.2 renderer and checks the SVG hotspot contract
      # (the `<a href>` markers equal the `[.svgmap]` ordinal tokens).
      # With an `output_dir` it writes the rendered pages at their
      # `image::` paths under that root and a manifest of
      # `{path, sha256, page, ordinals}` entries.
      #
      # Blocks with no `[.svgmap]` occurrences carry no plan: they are
      # reported under `skipped_blocks` and left untouched, never
      # overwritten with empty diagrams. Remark-only files without a
      # schema declaration are reported the same way.
      class Corpus
        HOTSPOT_PATTERN = /<a href="([^"]*)"/

        attr_reader :root, :manifests, :output_dir, :renderer, :entries,
                    :report

        def initialize(root:, manifests: nil, output_dir: nil, render: true,
                       renderer: Renderer.new, known_schemas: nil,
                       expected_manifest: nil)
          @root = File.expand_path(root.to_s)
          raise Error, "schemas root not found: #{@root}" unless Dir.exist?(@root)

          @manifests = Array(manifests).compact.map { |path| File.expand_path(path.to_s) }
          @output_dir = output_dir.nil? ? nil : File.expand_path(output_dir.to_s)
          @render = render
          @renderer = renderer
          @known_schemas = known_schemas
          @expected_manifest = expected_manifest
          if !@output_dir.nil? && !@render
            raise Error, "writing the corpus requires rendering (render: true)"
          end

          @entries = []
        end

        def render?
          @render
        end

        def write?
          !@output_dir.nil?
        end

        # Runs the corpus pass and returns the report Hash. Safe to
        # call once; repeated calls return the memoized report.
        def run
          return @report if @report

          @started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          reset
          target_files.each { |path| process_file(path) }
          finalize
          write_output if write?
          @report
        end

        def clean?
          result = run
          result["clean"]
        end

        private

        def reset
          @report = {
            "root" => @root,
            "output_dir" => @output_dir,
            "manifests" => @manifests,
            "files" => {
              "targets" => 0,
              "with_blocks" => 0,
              "parsed" => 0,
              "orphan" => 0,
            },
            "blocks" => {
              "total" => 0,
              "planned" => 0,
              "skipped" => 0,
            },
            "pages" => {
              "rendered" => 0,
              "written" => 0,
            },
            "diagnostics" => {},
            "skipped_blocks" => [],
            "parse_failures" => [],
            "page_count_mismatches" => [],
            "dim_errors" => [],
            "hotspot_mismatches" => [],
            "render_failures" => [],
            "svg_hotspot_mismatches" => [],
            "manifest_drift" => nil,
            "clean" => false,
            "elapsed" => 0,
          }
          @diagnostic_tally = Hash.new(0)
          @entries = []
        end

        # ---- target selection ----

        def target_files
          files = @manifests.empty? ? corpus_files : manifest_files
          @report["files"]["targets"] = files.length
          files
        end

        def corpus_files
          Dir.glob(File.join(root, "**", "*.exp"))
            .select { |path| File.file?(path) }
            .select { |path| File.read(path).include?("__expressg") }
        end

        def manifest_files
          paths = @manifests.flat_map { |manifest_path| manifest_paths(manifest_path) }
          paths.uniq.map { |path| File.expand_path(path) }.sort
            .select { |path| File.file?(path) && under_root?(path) }
        end

        def manifest_paths(manifest_path)
          data = YAML.load_file(manifest_path)
          schemas = data.is_a?(Hash) ? data["schemas"] : nil
          return [] unless schemas.is_a?(Hash)

          base = File.dirname(manifest_path)
          schemas.values.filter_map do |entry|
            entry["path"] if entry.is_a?(Hash) && entry["path"]
          end.map { |relative| File.expand_path(relative.to_s, base) }
        rescue SystemCallError, Psych::Exception => e
          raise Error, "cannot read schema manifest #{manifest_path}: #{e.message}"
        end

        def under_root?(path)
          predicate = root.end_with?(File::SEPARATOR) ? root : "#{root}#{File::SEPARATOR}"
          path.start_with?(predicate)
        end

        # ---- pass ----

        def process_file(path)
          text = File.read(path)
          return unless text.include?("__expressg")

          @report["files"]["with_blocks"] += 1
          repository = parse_file(path)
          if repository == :orphan
            process_orphan_file(path, text)
            return
          end
          return if repository.nil?

          schemas = Array(repository.schemas).compact
          if schemas.empty?
            process_orphan_file(path, text)
            return
          end

          @report["files"]["parsed"] += 1
          schemas.each { |schema| process_schema(path, repository, schema) }
        rescue StandardError => e
          @report["parse_failures"] << {
            "file" => relative_path(path),
            "error" => "#{e.class}: #{e.message}",
          }
        end

        # The Ruby parse lane raises SchemaNotFoundError on a remark-only
        # file where the native lane returns an empty repository; both
        # mean the same thing for the corpus: no schema to plan.
        def parse_file(path)
          Expressir::Express::Parser.from_file(path)
        rescue Expressir::SchemaNotFoundError
          :orphan
        rescue StandardError => e
          @report["parse_failures"] << {
            "file" => relative_path(path),
            "error" => "#{e.class}: #{e.message}",
          }
          nil
        end

        # A file that carries `__expressg` remark blocks but declares no
        # schema (the iso-10303 screw_thread_schema orphan blocks).
        def process_orphan_file(path, text)
          @report["files"]["orphan"] += 1
          text.scan(Survey::BLOCK_PATTERN) do |tag, body|
            schema_id = tag.split(".").first
            plan = PagePlan.from_remarks(
              schema_id: schema_id, remarks: [body.strip],
              base_dir: File.dirname(path), known_schemas: known_schema_ids
            )
            plan.diagrams.each do |diagram|
              @report["blocks"]["total"] += 1
              tally_diagnostics([diagram])
              record_skipped(path, schema_id, diagram, "no_schema")
            end
          end
        end

        def process_schema(path, repository, schema)
          plan = PagePlan.from_schema(
            schema, base_dir: File.dirname(path),
                    known_schemas: known_schema_ids, repository: repository
          )
          diagrams = plan.diagrams_for(schema.id)
          return if diagrams.empty?

          @report["blocks"]["total"] += diagrams.length
          tally_diagnostics(diagrams)
          documents = Pages.new(schema, plan: plan, repository: repository).export
          if documents.length != diagrams.length
            @report["page_count_mismatches"] << {
              "file" => relative_path(path),
              "schema" => schema.id.to_s,
              "diagrams" => diagrams.length,
              "documents" => documents.length,
            }
          end
          diagrams.each_with_index do |diagram, index|
            document = documents[index]
            next if document.nil?

            process_page(path, schema.id.to_s, diagram, document)
          end
        end

        def process_page(path, schema_id, diagram, document)
          if diagram.occurrences.empty?
            reason = diagram.has_svgmap ? "empty_svgmap" : "missing_svgmap"
            record_skipped(path, schema_id, diagram, reason)
            return
          end

          @report["blocks"]["planned"] += 1
          ordinals = diagram.ordinals.map(&:to_s)
          validate_dim(path, schema_id, diagram, document)
          validate_dim_hotspots(path, schema_id, diagram, document, ordinals)
          return unless render?

          render_page(path, schema_id, diagram, document, ordinals)
        end

        def validate_dim(path, schema_id, diagram, document)
          errors = Dim.errors(document)
          return if errors.empty?

          @report["dim_errors"] << {
            "file" => relative_path(path),
            "schema" => schema_id,
            "anchor" => diagram.anchor,
            "errors" => errors,
          }
        end

        def validate_dim_hotspots(path, schema_id, diagram, document, ordinals)
          links = document["graph"]["children"]
            .filter_map { |node| node.dig("link", "href") }
            .map(&:to_s)
          return if links.sort == ordinals.sort

          @report["hotspot_mismatches"] << {
            "file" => relative_path(path),
            "schema" => schema_id,
            "anchor" => diagram.anchor,
            "missing" => (ordinals - links).uniq,
            "extra" => (links - ordinals).uniq,
          }
        end

        def render_page(path, schema_id, diagram, document, ordinals)
          svg = render_svg(path, schema_id, diagram, document)
          return if svg.nil?

          @report["pages"]["rendered"] += 1
          hrefs = svg.scan(HOTSPOT_PATTERN).flatten
          if hrefs.sort != ordinals.sort
            @report["svg_hotspot_mismatches"] << {
              "file" => relative_path(path),
              "schema" => schema_id,
              "anchor" => diagram.anchor,
              "missing" => (ordinals - hrefs).uniq,
              "extra" => (hrefs - ordinals).uniq,
            }
          end

          manifest_path = image_relative_path(path, diagram.image)
          entry = Expressg.manifest_entry(
            path: manifest_path, bytes: svg, page: diagram.index,
            ordinals: diagram.ordinals
          )
          @entries << entry
          write_page(manifest_path, svg) if write?
        end

        def render_svg(path, schema_id, diagram, document)
          renderer.render(document)
        rescue StandardError => e
          @report["render_failures"] << {
            "file" => relative_path(path),
            "schema" => schema_id,
            "anchor" => diagram.anchor,
            "error" => "#{e.class}: #{e.message}",
          }
          nil
        end

        def image_relative_path(path, image)
          if image.nil? || image.to_s.empty?
            raise Error,
                  "diagram block in #{relative_path(path)} names no image"
          end

          target = File.expand_path(image.to_s, File.dirname(path))
          unless under_root?(target)
            raise Error,
                  "image path #{image.inspect} escapes the corpus root #{root}"
          end

          target.delete_prefix(root).delete_prefix(File::SEPARATOR)
            .tr("\\", "/")
        end

        def write_page(manifest_path, svg)
          target = File.join(output_dir, manifest_path)
          FileUtils.mkdir_p(File.dirname(target))
          File.binwrite(target, svg)
          @report["pages"]["written"] += 1
        end

        def record_skipped(path, schema_id, diagram, reason)
          @report["blocks"]["skipped"] += 1
          @report["skipped_blocks"] << {
            "file" => relative_path(path),
            "schema" => schema_id.to_s,
            "anchor" => diagram.anchor,
            "image" => diagram.image,
            "reason" => reason,
          }
        end

        def tally_diagnostics(diagrams)
          diagrams.each do |diagram|
            diagram.diagnostics.map(&:code).uniq.each do |code|
              @diagnostic_tally[code.to_s] += 1
            end
          end
        end

        # ---- finalize / output ----

        def finalize
          @report["diagnostics"] = Survey::DIAGNOSTIC_CODES
            .to_h { |code| [code.to_s, @diagnostic_tally[code.to_s]] }
          other = @diagnostic_tally.except(*Survey::DIAGNOSTIC_CODES.map(&:to_s))
          @report["other_diagnostics"] = other unless other.empty?
          @entries.sort_by! { |entry| entry["path"] }
          @report["manifest_drift"] = compute_manifest_drift
          @report["clean"] = failure_buckets_empty? &&
            (@report["manifest_drift"].nil? ||
              @report["manifest_drift"]["clean"])
          @report["elapsed"] =
            (Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started_at).round(2)
        end

        def failure_buckets_empty?
          %w[
            parse_failures page_count_mismatches dim_errors
            hotspot_mismatches render_failures svg_hotspot_mismatches
          ].all? { |key| Array(@report[key]).empty? }
        end

        def compute_manifest_drift
          return nil if @expected_manifest.nil?

          expected = JSON.parse(File.read(@expected_manifest))
          expected_by_path = Array(expected)
            .to_h { |entry| [entry["path"], entry] }
          actual_by_path = @entries.to_h { |entry| [entry["path"], entry] }
          missing = expected_by_path.keys - actual_by_path.keys
          extra = actual_by_path.keys - expected_by_path.keys
          changed = (expected_by_path.keys & actual_by_path.keys).reject do |path|
            expected_by_path[path] == actual_by_path[path]
          end
          {
            "path" => @expected_manifest,
            "missing" => missing.sort,
            "extra" => extra.sort,
            "changed" => changed.sort,
            "clean" => missing.empty? && extra.empty? && changed.empty?,
          }
        rescue SystemCallError, JSON::ParserError => e
          {
            "path" => @expected_manifest,
            "error" => "#{e.class}: #{e.message}",
            "clean" => false,
          }
        end

        def write_output
          FileUtils.mkdir_p(output_dir)
          manifest_path = File.join(output_dir, "manifest.json")
          File.write(manifest_path, "#{JSON.pretty_generate(@entries)}\n")
          @report["manifest"] = manifest_path
          @report["manifest_entries"] = @entries.length
        end

        def known_schema_ids
          @known_schema_ids ||= if @known_schemas
                                  @known_schemas.map(&:to_s)
                                else
                                  Survey.new(root: root).known_schema_ids
                                end
        end

        def relative_path(path)
          target = File.expand_path(path)
          prefix = root.end_with?(File::SEPARATOR) ? root : "#{root}#{File::SEPARATOR}"
          relative = target.start_with?(prefix) ? target.delete_prefix(prefix) : target
          relative.tr("\\", "/")
        end
      end
    end
  end
end
