#!/usr/bin/env ruby
# frozen_string_literal: true

# Issue #1060: Parser.from_exp on the native direct-model lane vs the Ruby
# Builder lane. Reports process CPU seconds (the metric the issue uses) on
# a generated 600-entity schema (about 85 KB) and the SRL
# geometric_model_schema fixtures when the stepmod corpus is present.
#
#   bundle exec ruby -Ilib benchmark/parser_from_exp_native.rb
#   STEPMOD_DIR=/path/to/iso-10303-stepmod bundle exec ruby -Ilib benchmark/parser_from_exp_native.rb

require "bundler/setup"
require "expressir"

def cpu_seconds
  Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
end

def measure(label)
  started = cpu_seconds
  model = yield
  elapsed = cpu_seconds - started
  entities = model.schemas.sum { |schema| Array(schema.entities).size }
  puts format("%-40s %8.3f s CPU  entities=%d", label, elapsed, entities)
  elapsed
end

def synth600(entities = 600)
  parts = ["SCHEMA synth_schema;"]
  entities.times do |i|
    parts << <<~EXP
      (* Entity #{i} note text *)
      ENTITY e#{i};
        a#{i} : INTEGER;
        b#{i} : STRING;
        c#{i} : LIST [1:?] OF REAL;
      WHERE
        WR#{i}: a#{i} > 0;
      END_ENTITY;
    EXP
  end
  parts << "END_SCHEMA;"
  parts.join("\n")
end

parser = Expressir::Express::Parser
lane_available = Expressir::Express::Core.bind?(:parse_to_model)
puts "native direct-model lane (parse_to_model) available: #{lane_available}"

syn = synth600
puts "synthetic 600-entity fixture: #{syn.bytesize} bytes"
native_time = measure("synth600 native direct-model (from_exp)") do
  parser.from_exp(syn)
end
ruby_time = measure("synth600 Ruby Builder (use_native: false)") do
  parser.from_exp(syn, use_native: false)
end
puts format("%-40s %8.2fx", "synth600 speedup", ruby_time / native_time)
puts

stepmod = ENV["STEPMOD_DIR"] ||
  File.expand_path("~/src/mn/iso-10303-stepmod")
srl_dir = File.join(stepmod, "data/resources/geometric_model_schema")
%w[geometric_model_schema.exp geometric_model_schema_annotated.exp].each do |name|
  path = File.join(srl_dir, name)
  next puts("skip missing #{path}") unless File.file?(path)

  source = File.read(path)
  puts "#{name}: #{source.bytesize} bytes"
  n_time = measure("#{name} native direct-model (from_exp)") do
    parser.from_exp(source)
  end
  r_time = measure("#{name} Ruby Builder (use_native: false)") do
    parser.from_exp(source, use_native: false)
  end
  puts format("%-40s %8.2fx", "#{name} speedup", r_time / n_time)
  puts
end
