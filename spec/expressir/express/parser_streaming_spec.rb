require "spec_helper"

RSpec.describe Expressir::Express::Parser do
  let(:source) do
    <<~EXP
      SCHEMA t;
        ENTITY e;
          x : STRING;
        END_ENTITY;
      END_SCHEMA;
    EXP
  end

  it "parses normally when use_streaming is not set" do
    exp_file = described_class.from_exp(source, skip_references: true)
    expect(exp_file.schemas.map(&:id)).to eq(["t"])
  end

  it "parses through the streaming builder when use_streaming is set" do
    skip "Native parser extension not available" unless Expressir::Express::Grammar::Parser.native_extension_available?

    exp_file = described_class.from_exp(source, skip_references: true,
                                                use_streaming: true)
    expect(exp_file.schemas.map(&:id)).to eq(["t"])
  end

  it "produces the same model as the default lane" do
    skip "Native parser extension not available" unless Expressir::Express::Grammar::Parser.native_extension_available?

    streamed = described_class.from_exp(source, skip_references: true,
                                                use_streaming: true)
    default = described_class.from_exp(source, skip_references: true)
    expect(streamed.to_hash).to eq(default.to_hash)
  end

  it "matches the default lane on the syntax fixture (remarks included)" do
    skip "Native parser extension not available" unless Expressir::Express::Grammar::Parser.native_extension_available?

    src = File.read(Expressir.root_path.join("spec/syntax/syntax.exp"))
    streamed = described_class.from_exp(src, skip_references: true,
                                             use_streaming: true)
    default = described_class.from_exp(src, skip_references: true)
    expect(streamed.to_hash).to eq(default.to_hash)
  end
end
