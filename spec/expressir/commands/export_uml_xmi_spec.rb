# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Expressir::Commands::ExportUmlXmi do
  it "writes the xmi to the --output path" do
    Dir.mktmpdir("uml-xmi-cli") do |dir|
      exp = File.join(dir, "s.exp")
      File.write(exp,
                 "SCHEMA s;\nENTITY e; x : STRING; END_ENTITY;\nEND_SCHEMA;\n")
      out = File.join(dir, "s.xmi")

      described_class.new({ output: out }).run(exp)

      document = File.read(out)
      expect(document).to include("<xmi:XMI")
      expect(document).to include('xmi:id="entity-e"')
    end
  end
end
