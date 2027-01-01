#!/usr/bin/env ruby
# frozen_string_literal: true

# Issue #1099: MCP xref Ruby-lane used-in indexing. The report walks a
# Part 21 population whose instances repeat references to the same
# targets; the old accumulation scanned the target's used-in Array per
# reference (O(references x instances)), the indexed pass collapses the
# per-instance references with a hash pass (O(references)). Reports
# process CPU seconds for the report generation (model and population
# parsing excluded) plus a digest of the rendered report so an A/B run
# proves output parity.
#
#   ruby -Ilib benchmark/xref_used_in.rb
#   INSTANCES=5000 REPEATS=6 ruby -Ilib benchmark/xref_used_in.rb
#
# Environment overrides: INSTANCES (default 3000), REPEATS (references
# per instance, default 5), REPS (default 5).

require "digest"
require "expressir"

def cpu_seconds
  Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
end

def median(values)
  sorted = values.sort
  mid = sorted.length / 2
  sorted.length.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
end

SCHEMA = <<~EXP
  SCHEMA xref_scale;
    ENTITY node;
      label : STRING;
      link : node;
    END_ENTITY;
    ENTITY hub;
      refs : LIST [0:?] OF node;
      owner : node;
    END_ENTITY;
    ENTITY pair;
      a : node;
      b : node;
    END_ENTITY;
  END_SCHEMA;
EXP

def population_source(instances, repeats)
  body = +"#1=NODE('hub0',$);\n#2=NODE('hub1',#1);\n"
  targets = Array.new(repeats) { |i| i.even? ? "#1" : "#2" }.join(",")
  instances.times do |i|
    hub_id = i + 3
    pair_id = i + instances + 3
    body << "##{hub_id}=HUB((#{targets}),#2);\n"
    body << "##{pair_id}=PAIR(#1,#2);\n"
  end
  body << "#999999=(PAIR(#1,#2)NODE('pair',$));\n"
  <<~P21
    ISO-10303-21;
    HEADER;
    FILE_NAME('xref.stp','2027-01-01T00:00:00',('a'),('o'),'p','s','a');
    FILE_SCHEMA(('xref_scale'));
    ENDSEC;
    DATA;
    #{body}ENDSEC;
    END-ISO-10303-21;
  P21
end

instances = Integer(ENV.fetch("INSTANCES", "3000"))
repeats = Integer(ENV.fetch("REPEATS", "5"))
reps = Integer(ENV.fetch("REPS", "5"))

model = Expressir::Express::Parser.from_exp(SCHEMA, skip_references: true)
population = Expressir::P21::Parser.parse(population_source(instances, repeats))

report = nil
times = Array.new(reps) do
  started = cpu_seconds
  report = Expressir::Mcp::Xref.ruby_report(model, population)
  cpu_seconds - started
end

puts "expressir=#{Expressir::Version::VERSION} ruby=#{RUBY_DESCRIPTION.split.first(2).join(' ')} " \
     "instances=#{instances} repeats=#{repeats} population=#{population.instances.size} " \
     "report_bytes=#{report.bytesize}"
puts format("xref ruby_report median=%.4fs all=[%s] sha=%s",
            median(times), times.map { |t| format("%.4f", t) }.join(","),
            Digest::SHA256.hexdigest(report)[0, 16])
