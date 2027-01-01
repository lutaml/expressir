#!/usr/bin/env ruby
# frozen_string_literal: true

# Issue #1061: PrettyFormatter::LineWrapper multibyte scaling. Wraps a
# single-line block remark of n "é " words (and the ASCII equivalent) at
# line_length 80 and reports the best-of-three process CPU time per size.
#
#   bundle exec ruby -Ilib benchmark/line_wrapper_multibyte.rb

require "bundler/setup"
require "expressir"

def cpu_seconds
  Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
end

wrapper = Expressir::Express::PrettyFormatter::LineWrapper.new(
  line_length: 80,
)
sizes = (ENV["SIZES"] || "1000,2000,4000,8000").split(",").map(&:to_i)

puts "n        ascii ms  multibyte ms     ratio"
sizes.each do |n|
  ascii = "(* #{'a ' * n}*)\n"
  multibyte = "(* #{'é ' * n}*)\n"
  wrapper.wrap(ascii)
  wrapper.wrap(multibyte)

  best = lambda do |text|
    Array.new(3) do
      GC.start
      started = cpu_seconds
      wrapper.wrap(text)
      (cpu_seconds - started) * 1000
    end.min
  end
  ascii_ms = best.call(ascii)
  multibyte_ms = best.call(multibyte)
  puts format("%-8d %12.3f %12.3f %9.2fx", n, ascii_ms, multibyte_ms,
              multibyte_ms / ascii_ms)
end
