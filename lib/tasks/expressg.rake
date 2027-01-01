# frozen_string_literal: true

# EXPRESS-G page regeneration for the iso-10303 corpus (expressir#1057).
#
# Read-only survey of the `__expressg` remark blocks and their PagePlan
# diagnostics:
#
#   bundle exec rake expressg:survey
#   EXPRESSG_SURVEY_JSON=/tmp/expressg-survey.json bundle exec rake expressg:survey
#
# Regenerate every referenced page SVG into a directory tree mirroring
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
# Regeneration renders DIM 0.2 through etassia; it requires an etassia
# engine carrying DIM 0.2 support (etassia/etassia#597 and
# etassia/etassia-rs#117) and fails fast with the renderer's message
# otherwise.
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

  def relative_dir(root, base_dir)
    require "pathname"

    relative = Pathname.new(base_dir).relative_path_from(Pathname.new(root))
    return "" if relative.to_s == "."

    relative.each_filename.to_a.join("/")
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

  def regenerate
    require "expressir"
    require "fileutils"
    require "json"

    root = File.expand_path(iso_schemas)
    output = output_root(root)
    state = regenerate_state(root, output)
    begin
      survey_files(state)
    rescue Expressir::Interop::Expressg::Error => e
      abort "expressg:regenerate: #{e.message}"
    end
    write_manifest(state)
    print_regenerate(state)
  end

  def output_root(root)
    output = ENV.fetch("EXPRESSG_OUTPUT_DIR", nil)
    if output.nil? || output.empty?
      abort "expressg:regenerate: set EXPRESSG_OUTPUT_DIR to the output " \
            "root (use #{root} to regenerate in place)"
    end

    File.expand_path(output)
  end

  def regenerate_state(root, output)
    survey = Expressir::Interop::Expressg::Survey.new(root: root)
    {
      root: root,
      output: output,
      survey: survey,
      known: survey.known_schema_ids,
      renderer: Expressir::Interop::Expressg::Renderer.new,
      entries: [],
      diagnostics: [],
      failures: [],
      parsed: 0,
      pages: 0,
    }
  end

  def survey_files(state)
    state[:survey].files.each do |path|
      text = File.read(path)
      next unless text.include?("__expressg")

      repository = parse_corpus_file(state, path)
      next if repository.nil?

      state[:parsed] += 1
      process_corpus_file(state, path, repository)
    end
  end

  def parse_corpus_file(state, path)
    Expressir::Express::Parser.from_file(path)
  rescue StandardError => e
    state[:failures] << { "file" => path, "error" => e.message }
    nil
  end

  def process_corpus_file(state, path, repository)
    base_dir = File.dirname(path)
    rel_dir = relative_dir(state[:root], base_dir)
    out_root = if rel_dir.empty?
                 state[:output]
               else
                 File.join(state[:output], rel_dir)
               end
    Array(repository.schemas).compact.each do |schema|
      plan = corpus_plan(state, schema, base_dir, repository)
      next if plan.diagrams_for(schema.id).empty?

      write_corpus_schema(state, schema, repository, base_dir, plan,
                          rel_dir, out_root)
    end
  end

  def corpus_plan(state, schema, base_dir, repository)
    Expressir::Interop::Expressg::PagePlan.from_schema(
      schema, base_dir: base_dir, known_schemas: state[:known],
              repository: repository
    )
  end

  def write_corpus_schema(state, schema, repository, base_dir, plan,
                          rel_dir, out_root)
    writer = Expressir::Interop::Expressg::RemarkPlan.new(
      schema, repository: repository, base_dir: base_dir,
              known_schemas: state[:known], plan: plan
    )
    state[:diagnostics].concat(writer.diagnostics)
    page_entries = writer.write(root: out_root, renderer: state[:renderer])
    state[:pages] += page_entries.length
    page_entries.each do |entry|
      entry = entry.merge(
        "path" => [rel_dir, entry["path"]]
          .reject { |part| part.nil? || part.empty? }
          .join("/"),
      )
      state[:entries] << entry
    end
  end

  def write_manifest(state)
    FileUtils.mkdir_p(state[:output])
    manifest_path = File.join(state[:output], "manifest.json")
    File.write(manifest_path, "#{JSON.pretty_generate(state[:entries])}\n")
  end

  def print_regenerate(state)
    manifest_path = File.join(state[:output], "manifest.json")
    puts "parsed #{state[:parsed]} schema files; wrote #{state[:pages]} " \
         "page SVG(s) under #{state[:output]}"
    puts "manifest: #{manifest_path} (#{state[:entries].length} entries)"
    unless state[:failures].empty?
      puts "parse failures: #{state[:failures].length}"
      state[:failures].each do |entry|
        puts "  - #{entry['file']}: #{entry['error']}"
      end
    end
    tally = state[:diagnostics].map(&:code).tally
    return if tally.empty?

    puts "diagnostics: #{format_counts(tally)}"
  end
end

namespace :expressg do
  desc "Survey the iso-10303 __expressg remark blocks and report PagePlan diagnostics (read-only)"
  task :survey do
    ExpressgTasks.survey
  end

  desc "Regenerate every __expressg page SVG into EXPRESSG_OUTPUT_DIR (fails fast without a DIM 0.2 etassia)"
  task :regenerate do
    ExpressgTasks.regenerate
  end
end
