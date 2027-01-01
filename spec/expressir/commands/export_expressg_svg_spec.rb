# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Expressir::Commands::ExportExpressgSvg do
  def write_schema(dir)
    exp = File.join(dir, "s.exp")
    File.write(exp,
               "SCHEMA s;\nENTITY e; x : STRING; END_ENTITY;\nEND_SCHEMA;\n")
    exp
  end

  def with_env(values)
    saved = values.to_h { |key, _| [key, ENV.fetch(key, nil)] }
    values.each { |key, value| ENV[key] = value }
    yield
  ensure
    saved.each do |key, value|
      value.nil? ? ENV.delete(key) : ENV[key] = value
    end
  end

  it "writes the etassia-rendered svg to the --output path" do
    Dir.mktmpdir("expressg-svg-cli") do |dir|
      exp = write_schema(dir)
      out = File.join(dir, "s.svg")

      begin
        described_class.new({ output: out }).run(exp)
      rescue Thor::Error => e
        skip "etassia DIM 0.2 renderer not available: #{e.message}" if e.message.include?("etassia")
        raise
      end

      document = File.read(out)
      expect(document).to include("<svg")
      expect(document).to include("<title>")
    end
  end

  it "reports a clear error when the etassia executable is missing" do
    Dir.mktmpdir("expressg-svg-cli") do |dir|
      exp = write_schema(dir)
      with_env("EXPRESSIR_ETASSIA_BIN" => "/nonexistent/etassia") do
        expect { described_class.new({}).run(exp) }
          .to raise_error(Thor::Error,
                          %r{etassia executable not found at /nonexistent/etassia})
      end
    end
  end
end
