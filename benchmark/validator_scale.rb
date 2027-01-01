#!/usr/bin/env ruby
# frozen_string_literal: true

# Issue #1099: Part 21 validator scale on a synthetic schema inventory
# of E entities / T types and a population of N instances (issue #1099
# audit residual: O(instances x entities) per-instance lookups and
# supertype closures). Reports process CPU seconds (the audit metric)
# for population validation and instance typing, plus a digest of the
# findings and of the typing result so an A/B run proves behavior
# parity.
#
#   ruby -Ilib benchmark/validator_scale.rb
#   ENTITIES=600 INSTANCES=6000 ruby -Ilib benchmark/validator_scale.rb
#
# Environment overrides: ENTITIES (default 300), INSTANCES (default
# 3000), TYPES (default 32), REPS (default 5), WARMUP (default 1).
# Use the same environment on both trees to compare.

require "digest"
require "json"
require "expressir"

def cpu_seconds
  Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
end

def measure
  started = cpu_seconds
  value = yield
  [value, cpu_seconds - started]
end

def median(values)
  sorted = values.sort
  mid = sorted.length / 2
  sorted.length.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
end

def bench(reps, warmup, &block)
  warmup.times(&block)
  times = Array.new(reps) { measure(&block).last }
  [median(times), times]
end

# A binary-tree entity hierarchy: e0 is the root, e_i's supertype is
# e_{(i-1)/2}. Every entity carries its own integer attribute and an
# enumeration attribute typed from one of the T named enum types; the
# root also carries a reference to e0 so validation walks instance
# typing through the closure.
def schema_source(entities:, types:)
  lines = ["SCHEMA validator_scale;"]
  types.times do |t|
    lines << "TYPE shade_#{t} = ENUMERATION OF (LIGHT, DARK); END_TYPE;"
  end
  lines << <<~EXP
    ENTITY e0;
      a : STRING;
      b : INTEGER;
      pick : shade_0;
      ref : e0;
    END_ENTITY;
  EXP
  (1...entities).each do |i|
    parent = (i - 1) / 2
    lines << <<~EXP
      ENTITY e#{i} SUBTYPE OF (e#{parent});
        attr_#{i} : INTEGER;
        pick_#{i} : shade_#{i % types};
      END_ENTITY;
    EXP
  end
  lines << "END_SCHEMA;"
  lines.join("\n")
end

# Mapped slots of a leaf instance in Part 21 order: the supertype
# chain nearest-first (each ancestor's own explicit attributes), then
# the leaf's own attributes. Every entity in the hierarchy inherits the
# root's four attributes and adds an integer and an enum attribute.
def leaf_params(entity, ordinal, target)
  values = []
  ancestor = (entity - 1) / 2
  while ancestor.positive?
    values << ordinal
    values << (ancestor.even? ? ".LIGHT." : ".DARK.")
    ancestor = (ancestor - 1) / 2
  end
  values.push("'s#{ordinal}'", ordinal, ".LIGHT.", "##{target}")
  values << ordinal
  values << (entity.even? ? ".LIGHT." : ".DARK.")
  values.join(",")
end

def population_source(entities:, instances:, types:)
  rng = Random.new(20_270_101)
  body = []
  leaves = (1...entities).to_a
  # Simple instances: one per requested instance; the reference targets
  # the next instance (wrapping) so every instance's typing closure is
  # exercised once.
  instances.times do |n|
    id = n + 1
    target = ((n + 1) % instances) + 1
    entity = leaves[rng.rand(leaves.length)]
    body << "##{id}=E#{entity}(#{leaf_params(entity, n, target)});"
  end
  # Sibling-leaf complex instances (2 own slots each), so Typing runs
  # the complex record path and ONEOF/closure checks.
  max_parent = (entities - 3) / 2
  complex_count = max_parent >= 1 ? [instances / 20, 1].max : 0
  complex_count.times do |c|
    parent = 1 + (c % max_parent)
    left = (2 * parent) + 1
    right = (2 * parent) + 2
    body << format(
      "#%d=(E%d(%d,.LIGHT.)E%d(%d,.DARK.));",
      instances + c + 1, left, c, right, c
    )
  end
  # One crafted invalid instance: unknown entity, bad enum value and a
  # bad value domain, so error paths are exercised too.
  body << format(
    "#%d=E1('bad',1,.UGLY.,#1,'not-an-int',.LIGHT.);",
    instances + complex_count + 1,
  )
  body << format("#%d=NOSUCH(1);", instances + complex_count + 2)

  <<~P21
    ISO-10303-21;
    HEADER;
    FILE_NAME('scale.stp','2027-01-01T00:00:00',('a'),('o'),'p','s','a');
    FILE_SCHEMA(('validator_scale'));
    ENDSEC;
    DATA;
    #{body.join("\n")}
    ENDSEC;
    END-ISO-10303-21;
  P21
end

entities = Integer(ENV.fetch("ENTITIES", "300"))
instances = Integer(ENV.fetch("INSTANCES", "3000"))
types = Integer(ENV.fetch("TYPES", "32"))
reps = Integer(ENV.fetch("REPS", "5"))
warmup = Integer(ENV.fetch("WARMUP", "1"))
abort "--entities must be >= 3 and --instances >= 1" if entities < 3 || instances < 1

schema_text = schema_source(entities: entities, types: types)
population_text = population_source(entities: entities,
                                    instances: instances, types: types)

schema, schema_cpu = measure do
  Expressir::Express::Parser.from_exp(schema_text, skip_references: true)
    .schemas.first
end
population, population_cpu = measure do
  Expressir::P21::Parser.parse(population_text)
end

puts "expressir=#{Expressir::Version::VERSION} ruby=#{RUBY_DESCRIPTION.split.first(2).join(' ')} " \
     "entities=#{entities} types=#{types} instances=#{instances} " \
     "nodes=#{population.instances.size}"
puts format("parse schema=%.4fs population=%.4fs schema_bytes=%d population_bytes=%d",
            schema_cpu, population_cpu, schema_text.bytesize,
            population_text.bytesize)

notes = nil
validate_cpu, validate_times = bench(reps, warmup) do
  notes = Expressir::P21::Validator.validate(population, schema)
end
puts format("validate median=%.4fs all=[%s] notes=%d sha=%s",
            validate_cpu, validate_times.map { |t| format("%.4f", t) }.join(","),
            notes.size,
            Digest::SHA256.hexdigest(
              JSON.generate(notes.map { |n| [n.id, n.severity, n.instance, n.message] }),
            )[0, 16])

typing = nil
typing_cpu, _typing_times = bench(reps, warmup) do
  typing = Expressir::P21::Typing.new(schema)
  population.instances.each_value { |record| typing.of(record) }
end
typing_digest = Digest::SHA256.hexdigest(
  JSON.generate(population.instances.map do |id, record|
    [id, typing.of(record).map(&:id), typing.issues(record)]
  end),
)[0, 16]
puts format("typing   median=%.4fs sha=%s", typing_cpu, typing_digest)
