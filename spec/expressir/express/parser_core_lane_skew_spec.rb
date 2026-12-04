require "spec_helper"
require "tempfile"

RSpec.describe Expressir::Express::Parser, "core lane under extension skew" do
  # The Core wrappers are always defined and raise NotImplementedError
  # for an extension older than a lane's bind, so the lane is chosen
  # against the bind itself. A skewed extension degrades to the older
  # lanes — it never crashes: 2.5.5 selected the resolved lane against
  # the wrapper, and its fallback double-parsed the wire (TypeError).
  let(:source) do
    <<~EXPRESS
      SCHEMA skew_schema;
        ENTITY first;
          ref : second;
        END_ENTITY;
        ENTITY second;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end
  let(:file) do
    Tempfile.new(["skew", ".exp"]).tap { |f| f.write(source); f.close }
  end

  before do
    skip "the core extension is unavailable" unless Expressir::Express::Core::NATIVE_AVAILABLE
    allow(::Expressir::Core).to receive(:respond_to?).and_call_original
  end

  def resolved_type(model)
    model.schemas.first.entities.first.attributes.first.type
  end

  it "takes the attach lane and the Ruby visitor when the resolved bind is absent" do
    allow(::Expressir::Core).to receive(:respond_to?)
      .with(:parse_to_model_resolved_hash).and_return(false)

    model = Expressir::Express::Parser.from_file(file.path)

    expect(model.core_wire).to be_a(String)
    expect(resolved_type(model).base_path).to end_with("skew_schema.second")
  end

  it "takes the magnus lane when the attached-hash binds are absent" do
    allow(::Expressir::Core).to receive(:respond_to?)
      .with(:parse_to_model_attached_hash).and_return(false)
    allow(::Expressir::Core).to receive(:respond_to?)
      .with(:parse_to_model_attached_with_wire).and_return(false)

    model = Expressir::Express::Parser.from_file(file.path)

    expect(model.core_wire).to be_nil
    expect(resolved_type(model).base_path).to end_with("skew_schema.second")
  end

  it "takes the hash fallback when the magnus bind raises" do
    allow(::Expressir::Core).to receive(:respond_to?)
      .with(:parse_to_model_attached_hash).and_return(false)
    allow(::Expressir::Core).to receive(:respond_to?)
      .with(:parse_to_model_attached_with_wire).and_return(false)
    allow(Expressir::Express::Core).to receive(:parse_to_model)
      .and_raise(NotImplementedError)

    model = Expressir::Express::Parser.from_file(file.path)

    expect(model.core_wire).to be_nil
    expect(resolved_type(model).base_path).to end_with("skew_schema.second")
  end
end
