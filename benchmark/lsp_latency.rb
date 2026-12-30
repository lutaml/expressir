#!/usr/bin/env ruby
# frozen_string_literal: true

# LSP latency receipts (expressir#981): end-to-end cold-open and edit
# latency on the Ruby Document/LSP path.
#
# Measures, on this box:
#   * cold open: Expressir::Lsp::Document.new(uri:, text:, path:) for one
#     schema file (default: the 186 KB geometric_model_schema_annotated.exp)
#     and for an SRL-scale schema set opened through
#     Expressir::Lsp::Workspace#open;
#   * edits: Document#update for a small local edit (the byte-diff span
#     the incremental core session applies) and for a full-replace update
#     (the whole document text, as full-sync clients send).
#
# Every sample records process CPU time (CLOCK_PROCESS_CPUTIME_ID, not
# inflated by other load on a shared box) and wall time; the table shows
# the best and median over N iterations after warmup. The active lane is
# printed: Expressir::VERSION, the native extension constant
# (Expressir::Express::Core::NATIVE_AVAILABLE), the incremental session
# switch (Expressir::Express::Core.incremental_session_available?), the
# document parse lane selector (native_direct_model / ruby_from_exp), and
# the load average.
#
# Usage (no bundler needed; `-Ilib` selects the worktree code while the
# native extension and gems come from the installed platform gem):
#   ruby -Ilib benchmark/lsp_latency.rb
#   ruby benchmark/lsp_latency.rb                 # installed gem
#   EXPRESSIR_DISABLE_NATIVE=1 ruby -Ilib benchmark/lsp_latency.rb --skip-srl
#                                                 # pure-Ruby from_exp fallback
#
# Environment overrides: LATENCY_SCHEMA, SRL_DIR, SRL_LIMIT, ITERATIONS,
# SRL_ITERATIONS, EDIT_ITERATIONS, WARMUP.

require "etc"
require "json"
require "optparse"
require "expressir"

$stdout.sync = true
$stderr.sync = true

DEFAULT_SCHEMA_PATHS = [
  "/Users/mulgogi/src/mn/iso-10303-stepmod/data/resources/" \
  "geometric_model_schema/geometric_model_schema_annotated.exp",
  "/Users/mulgogi/src/mn/iso-10303/schemas/resources/" \
  "geometric_model_schema/geometric_model_schema.exp",
].freeze

DEFAULT_SRL_DIRS = [
  "/Users/mulgogi/src/mn/iso-10303-stepmod/data/resources",
  "/Users/mulgogi/src/mn/iso-10303/schemas/resources",
].freeze

def default_options
  {
    schema: ENV["LATENCY_SCHEMA"] || DEFAULT_SCHEMA_PATHS.find { |path| File.file?(path) },
    srl_dir: ENV["SRL_DIR"] || DEFAULT_SRL_DIRS.find { |path| File.directory?(path) },
    srl_limit: ENV.fetch("SRL_LIMIT", "0").to_i,
    skip_srl: false,
    iterations: ENV.fetch("ITERATIONS", "3").to_i,
    srl_iterations: ENV.fetch("SRL_ITERATIONS", "3").to_i,
    edit_iterations: ENV.fetch("EDIT_ITERATIONS", "5").to_i,
    warmup: ENV.fetch("WARMUP", "1").to_i,
    json: false,
  }
end

def parse_options(argv)
  options = default_options
  OptionParser.new do |parser|
    parser.banner = "Usage: ruby benchmark/lsp_latency.rb [options]"
    parser.on("--schema PATH", "Schema file for the single-document cold open") do |value|
      options[:schema] = value
    end
    parser.on("--srl-dir PATH", "Directory of an SRL-scale schema set") do |value|
      options[:srl_dir] = value
    end
    parser.on("--srl-limit N", Integer, "Max schema files to open (0 = all)") do |value|
      options[:srl_limit] = value
    end
    parser.on("--skip-srl", "Skip the SRL-scale workspace open") do
      options[:skip_srl] = true
    end
    parser.on("--iterations N", Integer, "Cold-open iterations (default 3)") do |value|
      options[:iterations] = value
    end
    parser.on("--srl-iterations N", Integer,
              "SRL workspace open iterations (default 3)") do |value|
      options[:srl_iterations] = value
    end
    parser.on("--edit-iterations N", Integer,
              "Edit iterations (default 5)") do |value|
      options[:edit_iterations] = value
    end
    parser.on("--warmup N", Integer, "Warmup iterations (default 1)") do |value|
      options[:warmup] = value
    end
    parser.on("--json", "Emit the receipts as JSON") do
      options[:json] = true
    end
    parser.on("-h", "--help", "Show this help") do
      puts parser
      exit
    end
  end.parse!(argv)
  options
end

def lane_info
  core = Expressir::Express::Core
  {
    expressir_version: Expressir::VERSION,
    ruby: RUBY_DESCRIPTION.split.first(2).join(" "),
    platform: RUBY_PLATFORM,
    cpus: Etc.nprocessors,
    native_available: core::NATIVE_AVAILABLE,
    incremental_session_available: core.incremental_session_available?,
    document_lane: document_lane(core),
    disable_native_env: ENV.fetch("EXPRESSIR_DISABLE_NATIVE", nil),
    load_average: load_average,
  }
end

# The lane Expressir::Lsp::Document selects: the native direct-model lane
# (Core.parse_to_model_attached) when the extension binds it, else the
# Ruby from_exp parse.
def document_lane(core)
  return "ruby_from_exp" unless core::NATIVE_AVAILABLE
  return "native_direct_model" if core.bind?(:parse_to_model_attached)
  return "native_incremental_session" if core.incremental_session_available?

  "ruby_from_exp"
end

def load_average
  if File.readable?("/proc/loadavg")
    File.read("/proc/loadavg").split.first(3).map(&:to_f)
  else
    output = IO.popen(["uptime"], &:read).to_s
    match = output.match(/load averages?: ([\d.]+)[,\s]+([\d.]+)[,\s]+([\d.]+)/)
    match&.captures&.map(&:to_f)
  end
rescue StandardError
  nil
end

def measure
  cpu_start = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  wall_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  yield
  {
    cpu: Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu_start,
    wall: Process.clock_gettime(Process::CLOCK_MONOTONIC) - wall_start,
  }
end

def summarize(samples)
  cpus = samples.map { |sample| sample[:cpu] }.sort
  walls = samples.map { |sample| sample[:wall] }.sort
  {
    iterations: samples.length,
    best_cpu: cpus.first,
    median_cpu: median(cpus),
    best_wall: walls.first,
    median_wall: median(walls),
  }
end

def median(sorted)
  middle = sorted.length / 2
  sorted.length.odd? ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2.0
end

def uri_for(path)
  "file://#{File.expand_path(path)}"
end

def require_clean_document!(document)
  return if document.parse_error.nil?

  raise "parse error: #{document.parse_error.message}"
end

def bench_cold_open(path, warmup:, iterations:)
  text = File.read(path, encoding: "UTF-8")
  uri = uri_for(path)
  warmup.times do
    require_clean_document!(
      Expressir::Lsp::Document.new(uri: uri, text: text, path: path),
    )
  end
  samples = Array.new(iterations) do
    GC.start
    document = nil
    sample = measure do
      document = Expressir::Lsp::Document.new(uri: uri, text: text, path: path)
    end
    require_clean_document!(document)
    sample
  end
  summarize(samples).merge(path: path, bytes: text.bytesize)
end

def srl_schema_files(dir, limit)
  files = Dir.children(dir).sort.filter_map do |entry|
    path = File.join(dir, entry, "#{entry}.exp")
    path if File.file?(path)
  end
  if files.empty?
    files = Dir.glob(File.join(dir, "*", "*.exp")).reject do |path|
      File.basename(path).match?(/(?:_annotated|-pretty)\.exp\z/)
    end
  end
  limit.positive? ? files.first(limit) : files
end

def workspace_parse_failures(documents)
  open_workspace(documents).documents.each_value
    .select(&:parse_error).map(&:path)
end

def open_workspace(documents)
  workspace = Expressir::Lsp::Workspace.new
  documents.each do |path, text|
    workspace.open(uri: uri_for(path), text: text, path: path)
  end
  workspace
end

def bench_srl_workspace(dir, limit:, warmup:, iterations:)
  paths = srl_schema_files(dir, limit)
  documents = paths.to_h do |path|
    [path, File.read(path, encoding: "UTF-8")]
  end
  skipped = workspace_parse_failures(documents)
  clean = documents.except(*skipped)
  [warmup - 1, 0].max.times { open_workspace(clean) }
  samples = Array.new(iterations) do
    GC.start
    workspace = nil
    sample = measure { workspace = open_workspace(clean) }
    errors = workspace.documents.each_value.count(&:parse_error)
    raise "#{errors} clean schemas failed to parse" if errors.positive?

    sample
  end
  summarize(samples).merge(
    dir: dir,
    files: clean.length,
    bytes: clean.sum { |_, text| text.bytesize },
    skipped: skipped,
  )
end

def small_edit_variant(text)
  lines = text.lines
  entity_lines = lines.each_index.select do |index|
    lines[index].start_with?("ENTITY ")
  end
  raise "no ENTITY declaration to edit" if entity_lines.empty?

  middle = lines.length / 2
  index = entity_lines.min_by { |line| (line - middle).abs }
  lines[index] = lines[index].sub("ENTITY ", "ENTITY  ")
  lines.join
end

def full_replace_variant(text)
  "(* full replace *)\n#{text}\n(* end full replace *)\n"
end

def bench_update(path, edit_iterations:, warmup:)
  text = File.read(path, encoding: "UTF-8")
  changed = yield(text)
  raise "edit variant is identical to the source" if changed == text

  document = Expressir::Lsp::Document.new(
    uri: uri_for(path), text: text, path: path,
  )
  require_clean_document!(document)
  samples = []
  (warmup + edit_iterations).times do |step|
    target = step.even? ? changed : text
    sample = measure { document.update(target) }
    require_clean_document!(document)
    samples << sample if step >= warmup
  end
  summarize(samples)
end

def run_benchmarks(options)
  receipts = { lane: lane_info, edits: {} }
  schema_path = options[:schema]
  raise "schema file not found: #{schema_path.inspect}" unless schema_path && File.file?(schema_path)

  warn "cold open: #{schema_path} (#{options[:warmup]} warmup, #{options[:iterations]} iterations)"
  receipts[:schema] = bench_cold_open(
    schema_path,
    warmup: options[:warmup],
    iterations: options[:iterations],
  )
  warn "edits: small byte-diff update (#{options[:edit_iterations]} iterations)"
  receipts[:edits][:small] = bench_update(
    schema_path,
    edit_iterations: options[:edit_iterations],
    warmup: options[:warmup],
  ) { |text| small_edit_variant(text) }
  warn "edits: full-replace update (#{options[:edit_iterations]} iterations)"
  receipts[:edits][:full_replace] = bench_update(
    schema_path,
    edit_iterations: options[:edit_iterations],
    warmup: options[:warmup],
  ) { |text| full_replace_variant(text) }

  unless options[:skip_srl]
    dir = options[:srl_dir]
    raise "SRL directory not found: #{dir.inspect}" unless dir && File.directory?(dir)

    warn "SRL workspace open: #{dir} (#{options[:warmup]} warmup, #{options[:srl_iterations]} iterations)"

    receipts[:srl] = bench_srl_workspace(
      dir,
      limit: options[:srl_limit],
      warmup: options[:warmup],
      iterations: options[:srl_iterations],
    )
  end
  receipts
end

def print_row(label, files, bytes, stats)
  puts format(
    "%-26s %5d %9d %4d %10.3f %10.3f %10.3f %10.3f",
    label, files, bytes, stats[:iterations],
    stats[:best_cpu], stats[:median_cpu],
    stats[:best_wall], stats[:median_wall]
  )
end

def print_receipts(receipts)
  lane = receipts[:lane]
  puts "expressir LSP latency receipts (expressir#981)"
  puts "=" * 86
  puts "Expressir::VERSION: #{lane[:expressir_version]} " \
       "(#{lane[:ruby]}, #{lane[:platform]}, #{lane[:cpus]} CPUs)"
  puts "Lane: native=#{lane[:native_available]} " \
       "document=#{lane[:document_lane]} " \
       "incremental_session=#{lane[:incremental_session_available]} " \
       "EXPRESSIR_DISABLE_NATIVE=#{lane[:disable_native_env] || '(unset)'}"
  puts "Load average: #{lane[:load_average]&.map { |value| format('%.2f', value) }&.join(' ')}"
  puts
  puts "benchmark                  files     bytes    n   CPU s (best/med)  wall s (best/med)"
  puts "-" * 86
  schema = receipts[:schema]
  print_row("cold open schema", 1, schema[:bytes], schema)
  if receipts[:srl]
    srl = receipts[:srl]
    print_row("cold open SRL workspace", srl[:files], srl[:bytes], srl)
  end
  print_row("edit small (byte diff)", 1, schema[:bytes], receipts[:edits][:small])
  print_row("edit full replace", 1, schema[:bytes], receipts[:edits][:full_replace])
  puts
  puts "schema: #{schema[:path]}"
  if receipts[:srl]
    puts "srl dir: #{receipts[:srl][:dir]}"
    skipped = receipts[:srl][:skipped]
    unless skipped.empty?
      puts "srl skipped (#{skipped.length} unparseable): " \
           "#{skipped.map { |path| File.basename(path) }.join(', ')}"
    end
  end
end

options = parse_options(ARGV)
receipts = run_benchmarks(options)
if options[:json]
  puts JSON.pretty_generate(receipts)
else
  print_receipts(receipts)
end
