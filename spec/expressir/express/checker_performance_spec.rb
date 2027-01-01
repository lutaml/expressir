# frozen_string_literal: true

require "spec_helper"

# Issue #1059: the Ruby checker walk must stay proportional to the model.
# The schema-wide subclass memo used to key a plain Hash on the schema
# (Lutaml::Model::ComparableModel#hash walks the whole subtree), and every
# declaration lookup scanned the schema's collections, so a schema with
# many entities and WHERE rules cost quadratic work.
RSpec.describe Expressir::Express::Checker do
  def synthetic_source(name, count)
    entities = Array.new(count) do |i|
      <<~EXPRESS
        ENTITY #{name}_entity_#{i};
          attr_a : STRING;
          attr_b : REAL;
          attr_c : INTEGER;
          WHERE
            wr1 : SIZEOF(attr_a) > 0;
        END_ENTITY;
      EXPRESS
    end
    "SCHEMA #{name};\n#{entities.join}\nEND_SCHEMA;\n"
  end

  def ruby_walk(model)
    described_class.new(model, use_core: false).check
  end

  def cpu_seconds
    if defined?(Process::CLOCK_PROCESS_CPUTIME_ID)
      Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    else
      times = Process.times
      times.utime + times.stime
    end
  end

  it "scales linearly with the number of WHERE-rule entities" do
    # Windows' process-CPU clock resolution is coarse (~15 ms), so use
    # larger models there to stay above one timer tick.
    small_count = Gem.win_platform? ? 320 : 80
    small = Expressir::Express::Parser.from_exp(
      synthetic_source("perf_small", small_count), skip_references: true
    )
    big = Expressir::Express::Parser.from_exp(
      synthetic_source("perf_big", small_count * 4), skip_references: true
    )
    expect(ruby_walk(small).notes).to be_empty
    expect(ruby_walk(big).notes).to be_empty

    # Process CPU time is independent of the CI runner's load; the best
    # of three runs drops single-run GC jitter.
    best_time = lambda do |model|
      Array.new(3) do
        GC.start
        started = cpu_seconds
        ruby_walk(model)
        cpu_seconds - started
      end.min
    end
    small_time = best_time.call(small)
    big_time = best_time.call(big)
    skip "CPU timer resolution too coarse to compare" if small_time <= 0 || big_time <= 0

    # Four times the entities is four times the work; the whole-schema
    # hash per entity made the old walk ~16 times slower.
    expect(big_time).to be < (small_time * 8)
  end

  it "re-checks a model after it changes" do
    source = <<~EXPRESS
      SCHEMA recheck;
        ENTITY e;
          x : STRING;
        END_ENTITY;
        ENTITY sub SUBTYPE OF (e);
          y : STRING;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
    model = Expressir::Express::Parser.from_exp(source)
    checker = described_class.new(model, use_core: false)
    expect(checker.check.notes.map(&:id)).not_to include(:check_subtype_ref)

    entity = model.schemas.first.entities.find { |e| e.id == "e" }
    entity.id = "renamed"

    expect(checker.check.notes.map(&:id)).to include(:check_subtype_ref)
  end
end
