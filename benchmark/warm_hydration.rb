#!/usr/bin/env ruby
# frozen_string_literal: true

# Warm compiled-set hydration receipts (expressir#985): phase breakdown of
# Parser.from_files(..., compiled_set:) on an existing artifact.
#
# Warm load does not parse: it hydrates each file's wire through the core
# extension (Core::Set#next), wires parents, applies the remark/reference
# sidecars, builds the repository, and loads the item graph. Every phase is
# measured with process CPU time (CLOCK_PROCESS_CPUTIME_ID, immune to other
# load on a shared box) and wall time. A closing section prints the
# iteration-1 minus last-iteration delta, which isolates the fresh-process
# class-autoload/hydrator fixed cost (issue #1099).
#
# Usage (no bundler needed; `-Ilib` selects the worktree code while the
# native extension and gems come from the installed platform gem):
#   ruby -Ilib benchmark/warm_hydration.rb \
#     --corpus srl132.txt --root /path/to/iso-10303 --set /tmp/srl.exscs
#
#   --build   cold-compiles the artifact first when it is absent
#             (the normal from_files path writes the EXSCS1 set plus its
#             .remarks.json / .refs.json / .graph.json sidecars)
#
# The corpus file lists one EXPRESS source path per line. The 132-schema
# SRL corpus from the issue is the resources list in iso-10303's
# schemas-srl-html.yml:
#   ruby -ryaml -e 'puts YAML.safe_load_file(ARGV[0])["schemas"].values
#     .map { |v| File.expand_path(v["path"]) }' schemas-srl-html.yml \
#     > srl132.txt
#
# Files are listed relative to --root on the artifact wire; --root must be
# the directory those paths are relative to (the iso-10303 checkout).
#
# Environment overrides: ITERATIONS (default 2).

require "etc"
require "json"
require "optparse"
require "pathname"
require "expressir"

$stdout.sync = true

def default_options
  {
    corpus: ENV.fetch("CORPUS", nil),
    root: ENV.fetch("ROOT", nil),
    set: ENV.fetch("SET", nil),
    build: false,
    iterations: ENV.fetch("ITERATIONS", "2").to_i,
    node_count: ENV["NODE_COUNT"] == "1",
  }
end

def parse_options
  options = default_options
  OptionParser.new do |parser|
    parser.banner = "Usage: ruby -Ilib benchmark/warm_hydration.rb --corpus FILE --root DIR --set FILE"
    parser.on("--corpus FILE", "File listing one source path per line") { |v| options[:corpus] = v }
    parser.on("--root DIR", "Directory wire paths are relative to") { |v| options[:root] = v }
    parser.on("--set FILE", "Compiled-set (.exscs) artifact path") { |v| options[:set] = v }
    parser.on("--build", "Cold-compile the artifact when absent") { options[:build] = true }
    parser.on("--iterations N", Integer, "Warm-load iterations (default 2)") { |v| options[:iterations] = v }
    parser.on("--node-count", "Report node count and top classes") { options[:node_count] = true }
    parser.on("-h", "--help", "Show this help") do
      puts parser
      exit
    end
  end.parse!(ARGV)
  abort "--corpus, --root and --set are required" unless options[:corpus] && options[:root] && options[:set]
  options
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
  value = yield
  [value,
   Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu_start,
   Process.clock_gettime(Process::CLOCK_MONOTONIC) - wall_start]
end

def report(label, cpu, wall, extra = nil)
  puts format("  %-28s cpu=%8.3fs wall=%8.3fs%s", label, cpu, wall,
              extra ? "  #{extra}" : "")
end

# One warm load with the same phase decomposition as
# Parser.from_compiled_set, plus the opaque from_files(compiled_set:) call
# for the end-to-end number.
def warm_breakdown(parser, set_path, files, root)
  physical = files.to_h do |file|
    [Pathname.new(file).relative_path_from(root).to_s, file]
  end
  phases = Hash.new(0.0)
  wall_phases = Hash.new(0.0)

  set, phases[:open], wall_phases[:open] = measure { Expressir::Core::Set.open(set_path) }
  _, phases[:matches_sources], wall_phases[:matches_sources] = measure do
    set.matches_sources(physical)
  end

  models = []
  per_file = []
  loop do
    pair, cpu, wall = measure { set.next }
    break unless pair

    wire_path, model = pair
    per_file << [wire_path, cpu, wall]
    phases[:set_next_hydrate] += cpu
    wall_phases[:set_next_hydrate] += wall
    _, cpu, wall = measure do
      parser.send(:finalize_loaded_file, model, nil, wire_path,
                  include_source: nil)
    end
    phases[:finalize] += cpu
    wall_phases[:finalize] += wall
    models << model
  end

  remark_overlay = Expressir::Express::RemarkOverlay.load(set_path)
  refs_overlay = Expressir::Express::RefsOverlay.load(set_path)
  _, cpu, wall = measure do
    Expressir::Express::ModelTraversal.each_model(models, wire_parents: true) do |node, key|
      if remark_overlay && (entry = remark_overlay[key])
        Expressir::Express::RemarkOverlay.apply_entry(node, entry)
      end
      if refs_overlay && node.is_a?(Expressir::Model::References::SimpleReference)
        Expressir::Express::RefsOverlay.apply_base_path(node, refs_overlay[key])
      end
    end
  end
  phases[:parents_and_overlays] = cpu
  wall_phases[:parents_and_overlays] = wall

  repository, cpu, wall = measure do
    parser.send(:build_repository, models, skip_references: true)
  end
  phases[:build_repository] = cpu
  wall_phases[:build_repository] = wall

  graph_path = "#{set_path}.graph.json"
  if File.exist?(graph_path)
    graph_json, cpu, wall = measure { JSON.parse(File.read(graph_path)) }
    phases[:graph_json_parse] = cpu
    wall_phases[:graph_json_parse] = wall
    graph, cpu, wall = measure do
      Expressir::Model::Indexes::ItemGraph.from_tables(graph_json)
    end
    phases[:graph_from_tables] = cpu
    wall_phases[:graph_from_tables] = wall
    repository.item_graph = graph
  end

  phases[:total] = phases.values.sum
  wall_phases[:total] = wall_phases.values.sum
  [repository, models, phases, wall_phases, per_file]
end

options = parse_options
root = Pathname.new(options[:root])
files = File.readlines(options[:corpus], chomp: true).reject(&:empty?)
set_path = options[:set]

lane = {
  version: Expressir::Version::VERSION,
  ruby: RUBY_DESCRIPTION.split.first(2).join(" "),
  platform: RUBY_PLATFORM,
  cpus: Etc.nprocessors,
  native: Expressir::Express::Core::NATIVE_AVAILABLE,
  load_average: load_average,
}
puts "expressir=#{lane[:version]} ruby=#{lane[:ruby]} platform=#{lane[:platform]} " \
     "cpus=#{lane[:cpus]} native=#{lane[:native]}"
puts "load average: #{lane[:load_average]&.map { |v| format('%.2f', v) }&.join(' ')}"
puts "corpus=#{files.size} files root=#{root} set=#{set_path}"

parser = Expressir::Express::Parser

if options[:build] && !File.exist?(set_path)
  repo, cpu, wall = measure do
    parser.from_files(files, compiled_set: set_path, root_path: root.to_s)
  end
  puts "cold build: schemas=#{repo.schemas.size}"
  report("cold from_files(compiled_set)", cpu, wall)
end

abort "artifact not found: #{set_path}" unless File.exist?(set_path)

iterations = []
options[:iterations].times do |iteration|
  puts "\n=== warm load iteration #{iteration + 1} ==="
  repo, models, phases, wall_phases, per_file =
    warm_breakdown(parser, set_path, files, root)
  iterations << phases
  puts "models=#{models.size} schemas=#{repo.schemas.size}"
  %i[open matches_sources set_next_hydrate finalize parents_and_overlays
     build_repository graph_json_parse graph_from_tables total].each do |phase|
    report(phase.to_s, phases[phase], wall_phases[phase])
  end
  per_file.sort_by { |_, cpu, _| -cpu }.first(5).each do |wire_path, cpu, wall|
    puts format("    slowest set.next: cpu=%7.3fs wall=%7.3fs  %s", cpu, wall, wire_path)
  end
  next unless options[:node_count]

  nodes = 0
  classes = Hash.new(0)
  Expressir::Express::ModelTraversal.each_model(models) do |node, _key|
    nodes += 1
    classes[node.class.name] += 1
  end
  puts "  nodes=#{nodes} top classes=#{classes.sort_by { |_, n| -n }.first(10).inspect}"
end

# The first iteration in a fresh process also autoloads the model classes
# (lutaml attribute metadata) and compiles the per-class wire hydrators;
# the delta against the last iteration isolates that fixed cost.
if iterations.size > 1
  fresh = iterations.first
  steady = iterations.last
  puts "\n=== fresh-process fixed cost (iteration 1 - last iteration) ==="
  %i[set_next_hydrate finalize parents_and_overlays total].each do |phase|
    puts format("  %-28s cpu=%+8.3fs", phase, fresh[phase] - steady[phase])
  end
end

puts "\n=== opaque Parser.from_files(compiled_set:) ==="
repo, cpu, wall = measure do
  parser.from_files(files, compiled_set: set_path, root_path: root.to_s)
end
report("from_files(compiled_set)", cpu, wall, "schemas=#{repo.schemas.size}")
