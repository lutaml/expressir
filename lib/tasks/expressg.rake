# frozen_string_literal: true

# EXPRESS-G page regeneration and checks for the iso-10303 corpus
# (expressir#1057, #1091).
#
# Read-only survey of the `__expressg` remark blocks and their PagePlan
# diagnostics:
#
#   bundle exec rake expressg:survey
#   EXPRESSG_SURVEY_JSON=/tmp/expressg-survey.json bundle exec rake expressg:survey
#
# Dry-run check: parses every target schema, validates every page DIM
# 0.2 document, renders through etassia and verifies the SVG hotspot
# contract (`<a href>` markers equal the svgmap ordinal tokens). Nothing
# is written:
#
#   bundle exec rake expressg:check
#   EXPRESSG_MANIFESTS=schemas-srl.yml,schemas_module.yml \
#     EXPRESSG_REPORT_JSON=/tmp/expressg-check.json bundle exec rake expressg:check
#
# Regenerate every plannable page SVG into a directory tree mirroring
# schemas/ (ISO_10303_SCHEMAS defaults to ~/src/mn/iso-10303/schemas):
#
#   EXPRESSG_OUTPUT_DIR=/tmp/expressg-out bundle exec rake expressg:regenerate
#
# Regenerate in place by pointing EXPRESSG_OUTPUT_DIR at the corpus
# schemas root:
#
#   EXPRESSG_OUTPUT_DIR=~/src/mn/iso-10303/schemas \
#     bundle exec rake expressg:regenerate
#
# EXPRESSG_MANIFESTS restricts either task to the schemas listed in the
# named schema manifests (comma separated, paths relative to the working
# directory, e.g. `schemas-srl.yml,schemas_module.yml`); unset means
# every `.exp` file under the schemas root. Blocks without a `[.svgmap]`
# hotspot plan are reported and left untouched.
#
# Rendering needs an etassia engine carrying DIM 0.2 support
# (etassia/etassia#597, etassia/etassia-rs#117). Set
# EXPRESSIR_ETASSIA_LIB to an etassia-native gem/checkout root to render
# in-process (fast); otherwise the renderer falls back to the per-page
# bridge or CLI and fails fast when no engine exists.
module ExpressgTasks
  DIAGNOSTIC_SECTIONS = %w[
    missing_image non_contiguous_ordinals duplicate_ordinal
    malformed_target unknown_schema
  ].freeze

  module_function

  def iso_schemas
    ENV["ISO_10303_SCHEMAS"] ||
      File.expand_path("~/src/mn/iso-10303/schemas")
  end

  def manifest_list
    raw = ENV.fetch("EXPRESSG_MANIFESTS", nil)
    return [] if raw.nil? || raw.strip.empty?

    raw.split(/[,\s]+/).reject(&:empty?).map { |path| File.expand_path(path) }
  end

  def survey
    require "expressir"
    require "json"

    report = Expressir::Interop::Expressg::Survey.new(
      root: iso_schemas,
    ).run
    if (path = ENV.fetch("EXPRESSG_SURVEY_JSON", nil))
      File.write(path, "#{JSON.pretty_generate(report)}\n")
    end
    print_survey(report)
  end

  def print_survey(report)
    puts "root: #{report['root']}"
    puts "exp files: #{report['files']} " \
         "(#{report['files_with_blocks']} with __expressg blocks)"
    puts "blocks: #{report['blocks']} (plain: #{report['plain_blocks']}) " \
         "hotspots: #{report['hotspots']}"
    puts "images referenced: #{report['images']['referenced']} " \
         "present: #{report['images']['present']} " \
         "missing: #{report['images']['missing']} " \
         "(svg files: #{report['svg_files']})"
    puts "diagnostics: #{format_counts(report['diagnostics'])}"
    unless report["other_diagnostics"].empty?
      puts "other diagnostics: #{format_counts(report['other_diagnostics'])}"
    end

    DIAGNOSTIC_SECTIONS.each do |code|
      print_flagged(report["flagged"], code)
    end
    print_roundtrip(report["roundtrip_failures"])
  end

  def format_counts(counts)
    counts.map { |code, count| "#{code}=#{count}" }.join(" ")
  end

  def print_flagged(flagged, code)
    entries = flagged.select { |entry| entry["code"] == code }
    return if entries.empty?

    blocks = entries.map { |entry| [entry["file"], entry["anchor"]] }.uniq
    puts
    puts "#{code} (#{entries.length} diagnostics in #{blocks.length} blocks):"
    entries.each do |entry|
      puts "  - #{entry['schema_id']} / #{entry['anchor']} " \
           "[#{entry['file']}]: #{entry['message']}"
    end
  end

  def print_roundtrip(failures)
    return if failures.empty?

    puts
    puts "roundtrip failures: #{failures.length}"
    failures.each do |entry|
      puts "  - #{entry['file']} / #{entry['anchor']}"
    end
  end

  def check
    require "expressir"
    require "json"

    root = File.expand_path(iso_schemas)
    report = Expressir::Interop::Expressg::Corpus.new(
      root: root,
      manifests: manifest_list,
      render: ENV.fetch("EXPRESSG_RENDER", "1") != "0",
      expected_manifest: ENV.fetch("EXPRESSG_MANIFEST", nil),
    ).run
    if (path = ENV.fetch("EXPRESSG_REPORT_JSON", nil))
      File.write(path, "#{JSON.pretty_generate(report)}\n")
    end
    print_check(report)
    return if report["clean"]

    abort "expressg:check: #{failure_summary(report)}"
  end

  def print_check(report)
    puts "root: #{report['root']}"
    unless report["manifests"].empty?
      puts "manifests: #{report['manifests'].join(', ')}"
    end
    files = report["files"]
    puts "files: #{files['targets']} target(s), " \
         "#{files['with_blocks']} with __expressg blocks, " \
         "#{files['parsed']} parsed, #{files['orphan']} orphan remark file(s)"
    blocks = report["blocks"]
    puts "blocks: #{blocks['total']} " \
         "(plannable: #{blocks['planned']}, skipped: #{blocks['skipped']})"
    pages = report["pages"]
    puts "pages: #{pages['rendered']} rendered"
    puts "diagnostics: #{format_counts(report['diagnostics'])}"
    print_skipped(report["skipped_blocks"])
    print_manifest_drift(report["manifest_drift"])
    report_failures(report)
    puts "check: #{report['clean'] ? 'clean' : 'FAILED'} " \
         "(#{report['elapsed']}s)"
  end

  def regenerate
    require "expressir"

    root = File.expand_path(iso_schemas)
    output = output_root(root)
    report = Expressir::Interop::Expressg::Corpus.new(
      root: root,
      manifests: manifest_list,
      output_dir: output,
      render: true,
    ).run
    print_regenerate(report)
    return if report["clean"]

    abort "expressg:regenerate: #{failure_summary(report)}"
  end

  def output_root(root)
    output = ENV.fetch("EXPRESSG_OUTPUT_DIR", nil)
    if output.nil? || output.empty?
      abort "expressg:regenerate: set EXPRESSG_OUTPUT_DIR to the output " \
            "root (use #{root} to regenerate in place)"
    end

    File.expand_path(output)
  end

  def print_regenerate(report)
    files = report["files"]
    blocks = report["blocks"]
    puts "parsed #{files['parsed']} schema file(s); wrote " \
         "#{report['pages']['written']} page SVG(s) under " \
         "#{report['output_dir']}"
    puts "manifest: #{report['manifest']} " \
         "(#{report['manifest_entries']} entries)"
    puts "blocks: #{blocks['total']} " \
         "(plannable: #{blocks['planned']}, skipped: #{blocks['skipped']})"
    puts "diagnostics: #{format_counts(report['diagnostics'])}"
    print_skipped(report["skipped_blocks"])
    report_failures(report)
  end

  def print_skipped(skipped)
    return if skipped.empty?

    tally = skipped.map { |entry| entry["reason"] }.tally
    puts "skipped blocks (no hotspot plan, legacy assets untouched): " \
         "#{format_counts(tally)}"
  end

  def print_manifest_drift(drift)
    return if drift.nil?

    if drift["error"]
      puts "manifest drift: ERROR #{drift['error']}"
      return
    end
    puts "manifest drift vs #{drift['path']}: " \
         "missing=#{drift['missing'].length} " \
         "extra=#{drift['extra'].length} " \
         "changed=#{drift['changed'].length}"
    drift["changed"].first(20).each do |path|
      puts "  - changed: #{path}"
    end
    drift["missing"].first(20).each { |path| puts "  - missing: #{path}" }
    drift["extra"].first(20).each { |path| puts "  - extra: #{path}" }
  end

  def report_failures(report)
    sections = [
      ["parse failures", "parse_failures", "file", "error"],
      ["page count mismatches", "page_count_mismatches", "file", nil],
      ["DIM validation errors", "dim_errors", "file", "errors"],
      ["DIM hotspot mismatches", "hotspot_mismatches", "file", nil],
      ["render failures", "render_failures", "file", "error"],
      ["SVG hotspot mismatches", "svg_hotspot_mismatches", "file", nil],
    ]
    sections.each do |title, key, file_key, detail_key|
      entries = Array(report[key])
      next if entries.empty?

      puts
      puts "#{title} (#{entries.length}):"
      entries.first(30).each do |entry|
        location = entry[file_key].to_s
        anchor = entry["anchor"]
        location = "#{location} / #{anchor}" if anchor
        detail = detail_key ? entry[detail_key] : nil
        detail = detail.join("; ") if detail.is_a?(Array)
        suffix = detail ? ": #{detail}" : ""
        puts "  - #{location}#{suffix}"
      end
      remaining = entries.length - 30
      puts "  ... +#{remaining} more" if remaining.positive?
    end
  end

  def failure_summary(report)
    counts = {
      "parse failures" => report["parse_failures"].length,
      "page count mismatches" => report["page_count_mismatches"].length,
      "DIM errors" => report["dim_errors"].length,
      "DIM hotspot mismatches" => report["hotspot_mismatches"].length,
      "render failures" => report["render_failures"].length,
      "SVG hotspot mismatches" => report["svg_hotspot_mismatches"].length,
    }
    counts = counts.reject { |_key, value| value.zero? }
    if report["manifest_drift"] && !report["manifest_drift"]["clean"]
      counts["manifest drift"] = 1
    end
    counts.map { |key, value| "#{key}=#{value}" }.join(" ")
  end
end

namespace :expressg do
  desc "Survey the iso-10303 __expressg remark blocks and report PagePlan diagnostics (read-only)"
  task :survey do
    ExpressgTasks.survey
  end

  desc "Dry-run check: validate and render every target schema's EXPRESS-G pages without writing"
  task :check do
    ExpressgTasks.check
  end

  desc "Regenerate every plannable __expressg page SVG into EXPRESSG_OUTPUT_DIR"
  task :regenerate do
    ExpressgTasks.regenerate
  end
end
