# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Expressir::Commands::ExportExpressgSvg do
  it "writes the svg to the --output path" do
    Dir.mktmpdir("expressg-svg-cli") do |dir|
      exp = File.join(dir, "s.exp")
      File.write(exp,
                 "SCHEMA s;\nENTITY e; x : STRING; END_ENTITY;\nEND_SCHEMA;\n")
      out = File.join(dir, "s.svg")

      described_class.new({ output: out }).run(exp)

      document = File.read(out)
      expect(document).to include("<svg")
      expect(document).to include('data-node-id="entity-e"')
    end
  end
end
