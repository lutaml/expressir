# frozen_string_literal: true

require "spec_helper"
require "expressir"

RSpec.describe Expressir::HttpApi::RateLimiter do
  let(:now) { [100.0] }
  let(:clock) { -> { now[0] } }
  let(:limiter) do
    described_class.new(requests: 2, window_seconds: 10, clock: clock)
  end

  it "allows a burst of requests and then rejects with retry instructions" do
    first = limiter.check("tenant:alpha")
    second = limiter.check("tenant:alpha")
    third = limiter.check("tenant:alpha")
    aggregate_failures do
      expect(first.allowed?).to be(true)
      expect(first.limit).to eq(2)
      expect(first.remaining).to eq(1)
      expect(first.retry_after).to eq(0)
      expect(first.reset_after).to eq(5)
      expect(second.allowed?).to be(true)
      expect(second.remaining).to eq(0)
      expect(second.reset_after).to eq(10)
      expect(third.allowed?).to be(false)
      expect(third.remaining).to eq(0)
      expect(third.retry_after).to eq(5)
      expect(third.reset_after).to eq(10)
    end
  end

  it "refills continuously over the window" do
    limiter.check("tenant:alpha")
    limiter.check("tenant:alpha")
    now[0] += 4.9
    still_limited = limiter.check("tenant:alpha")
    now[0] += 0.1
    refilled = limiter.check("tenant:alpha")
    now[0] += 100
    full = limiter.check("tenant:alpha")
    aggregate_failures do
      expect(still_limited.allowed?).to be(false)
      expect(refilled.allowed?).to be(true)
      expect(refilled.remaining).to eq(0)
      expect(full.allowed?).to be(true)
      expect(full.remaining).to eq(1)
    end
  end

  it "isolates buckets by key" do
    limiter.check("tenant:alpha")
    limiter.check("tenant:alpha")
    exhausted = limiter.check("tenant:alpha")
    other = limiter.check("tenant:beta")
    aggregate_failures do
      expect(exhausted.allowed?).to be(false)
      expect(other.allowed?).to be(true)
    end
  end

  it "caps the bucket map by dropping fully refilled and then oldest buckets" do
    limited = described_class.new(requests: 1, window_seconds: 60,
                                  max_keys: 2, clock: clock)
    limited.check("a")
    limited.check("b")
    limited.check("c")
    assert_first = limited.check("a")
    expect(assert_first.allowed?).to be(true)
    now[0] += 120
    limited.check("b")
    limited.check("c")
    again = limited.check("b")
    expect(again.allowed?).to be(false)
  end

  it "validates constructor arguments" do
    aggregate_failures do
      expect { described_class.new(requests: 0, window_seconds: 60) }
        .to raise_error(ArgumentError, /requests/)
      expect { described_class.new(requests: -1, window_seconds: 60) }
        .to raise_error(ArgumentError, /requests/)
      expect { described_class.new(requests: 1, window_seconds: 0) }
        .to raise_error(ArgumentError, /window_seconds/)
      expect { described_class.new(requests: 1, window_seconds: Float::INFINITY) }
        .to raise_error(ArgumentError, /window_seconds/)
      expect do
        described_class.new(requests: 1, window_seconds: 60, max_keys: 0)
      end.to raise_error(ArgumentError, /max_keys/)
    end
  end
end
