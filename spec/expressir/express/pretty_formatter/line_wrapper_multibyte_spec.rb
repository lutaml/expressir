# frozen_string_literal: true

require "spec_helper"

# Issue #1061: LineWrapper scanned lines with character indexing
# (`line[index]`, `line[index, 2]`, ...), which rescans from the start on
# every step for multibyte text and made wrapping quadratic. The scan now
# walks bytes with a parallel character column; widths stay character
# based (the formatter's rule), and packing slices recorded byte columns.
RSpec.describe Expressir::Express::PrettyFormatter::LineWrapper do
  def wrap(text, line_length:, indent: 4)
    described_class.new(line_length: line_length, indent: indent).wrap(text)
  end

  def cpu_seconds
    if defined?(Process::CLOCK_PROCESS_CPUTIME_ID)
      Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    else
      times = Process.times
      times.utime + times.stime
    end
  end

  def cpu_time
    started = cpu_seconds
    yield
    cpu_seconds - started
  end

  it "wraps a multibyte remark on character widths" do
    word = "é"
    words = [word] * 25
    source = "SCHEMA s;\n(* #{words.join(' ')} *)\nEND_SCHEMA;\n"
    output = wrap(source, line_length: 20)
    ten = ([word] * 10).join(" ")
    five = ([word] * 5).join(" ")

    expect(output).to eq(
      ["SCHEMA s;", "(*", ten, ten, five, "*)", "END_SCHEMA;", ""].join("\n"),
    )
    expect(output.split("\n").map(&:length).max).to be <= 20
    expect(Expressir::Express::Parser.from_exp(output).schemas.first.id)
      .to eq("s")
  end

  it "wraps CJK and emoji remarks on character widths" do
    words = ["中文", "😀", "é", "a"] * 8
    source = "SCHEMA s;\n(* #{words.join(' ')} *)\nEND_SCHEMA;\n"
    output = wrap(source, line_length: 20)

    expect(output.split("\n").map(&:length).max).to be <= 20
    expect(output.gsub(/\s+/, " ").strip)
      .to eq("SCHEMA s; (* #{words.join(' ')} *) END_SCHEMA;")
    parsed = Expressir::Express::Parser.from_exp(output)
    expect(parsed.schemas.first.id).to eq("s")
  end

  it "never splits a multibyte string literal when wrapping code lines" do
    literal = "'héllo wörld #{'é' * 30}'"
    source = "SCHEMA s;\nCONSTANT c : STRING := #{literal};\n" \
             "END_CONSTANT;\nEND_SCHEMA;\n"
    output = wrap(source, line_length: 30)

    expect(output).to include(literal)
    expect(output.scan(literal).length).to eq(1)
    parsed = Expressir::Express::Parser.from_exp(output)
    expect(parsed.schemas.first.constants.first.expression.value)
      .to eq(literal[1..-2])
  end

  it "leaves a line carrying a multibyte trailing remark intact" do
    remark = "é " * 40
    line = "  value : INTEGER; -- #{remark}".rstrip
    source = "SCHEMA s;\nENTITY e;\n#{line}\nEND_ENTITY;\nEND_SCHEMA;\n"
    output = wrap(source, line_length: 30)

    expect(output).to include(line)
  end

  it "scales linearly on a long multibyte remark" do
    wrapper = described_class.new(line_length: 80)
    small_word = "é "
    ascii_word = "a "
    small = "(* #{small_word * 1500}*)\n"
    large = "(* #{small_word * 6000}*)\n"
    ascii = "(* #{ascii_word * 6000}*)\n"
    wrapper.wrap(small)

    best_of_three = lambda do |text|
      Array.new(3) do
        GC.start
        cpu_time { wrapper.wrap(text) }
      end.min
    end
    small_time = best_of_three.call(small)
    large_time = best_of_three.call(large)
    ascii_time = best_of_three.call(ascii)
    if [small_time, large_time, ascii_time].any? { |t| t <= 0 }
      skip "CPU timer resolution too coarse to compare"
    end

    # 4x the input: linear is ~4x, the old character-indexed scan was
    # ~16x. A generous 8x ceiling keeps CI jitter from flaking.
    expect(large_time).to be < small_time * 8
    # Multibyte does not degrade beyond the ASCII scan of the same shape.
    expect(large_time).to be < (ascii_time * 6) + 0.005
  end
end
