# frozen_string_literal: true

module Expressir
  module HttpApi
    # In-memory token-bucket rate limiter for the hosted validation
    # service (expressir#1098). Each key (a tenant id, or the peer
    # address for unauthenticated requests) owns a bucket of `requests`
    # tokens refilled continuously over `window_seconds`. State is per
    # process and resets on restart; an exhausted bucket yields a
    # rejected Result carrying Retry-After seconds.
    class RateLimiter
      Result = Struct.new(:allowed, :limit, :remaining, :retry_after,
                          :reset_after, keyword_init: true) do
        def allowed?
          allowed
        end
      end

      DEFAULT_MAX_KEYS = 4096

      attr_reader :requests, :window_seconds

      def initialize(requests:, window_seconds:, max_keys: DEFAULT_MAX_KEYS,
                     clock: nil)
        @requests = positive_integer(requests, "requests")
        @window_seconds = positive_number(window_seconds, "window_seconds")
        @max_keys = positive_integer(max_keys, "max_keys")
        @refill_per_second = @requests.to_f / @window_seconds
        @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
        @buckets = {}
        @mutex = Mutex.new
      end

      # Consumes one token from the key's bucket. Returns a Result with
      # the remaining quota, the wait in whole seconds until one token
      # is available (retry_after) and the wait until the bucket is full
      # again (reset_after).
      def check(key)
        now = @clock.call
        @mutex.synchronize do
          tokens = refill(key, now)
          if tokens >= 1.0
            tokens -= 1.0
            store(key, tokens, now)
            Result.new(
              allowed: true, limit: @requests, remaining: tokens.floor,
              retry_after: 0, reset_after: seconds_to_full(tokens)
            )
          else
            store(key, tokens, now)
            Result.new(
              allowed: false, limit: @requests, remaining: 0,
              retry_after: [((1.0 - tokens) / @refill_per_second).ceil, 1].max,
              reset_after: seconds_to_full(tokens)
            )
          end
        end
      end

      private

      def store(key, tokens, now)
        @buckets[key] = [tokens, now]
        prune(now) if @buckets.size > @max_keys
      end

      def refill(key, now)
        entry = @buckets[key]
        return @requests.to_f unless entry

        tokens, updated = entry
        elapsed = [now - updated, 0.0].max
        [tokens + (elapsed * @refill_per_second), @requests.to_f].min
      end

      def seconds_to_full(tokens)
        ((@requests - tokens) / @refill_per_second).ceil
      end

      # Drops fully refilled buckets first, then the oldest buckets, so
      # an unauthenticated IP-keyed deployment cannot grow the map
      # without bound.
      def prune(now)
        @buckets.delete_if do |_, (tokens, updated)|
          tokens + ((now - updated) * @refill_per_second) >= @requests
        end
        while @buckets.size > @max_keys
          oldest = @buckets.min_by { |_, (_, updated)| updated }&.first
          break if oldest.nil?

          @buckets.delete(oldest)
        end
      end

      def positive_integer(value, label)
        number = if value.is_a?(Integer)
                   value
                 else
                   Integer(value.to_s.strip, 10)
                 end
        raise ArgumentError, "#{label} must be a positive integer" unless number.positive?

        number
      rescue ArgumentError, TypeError
        raise ArgumentError, "#{label} must be a positive integer"
      end

      def positive_number(value, label)
        number = Float(value)
        unless number.positive? && number.finite?
          raise ArgumentError, "#{label} must be a positive number"
        end

        number
      rescue ArgumentError, TypeError
        raise ArgumentError, "#{label} must be a positive number"
      end
    end
  end
end
