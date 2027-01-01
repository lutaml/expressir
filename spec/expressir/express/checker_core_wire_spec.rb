# frozen_string_literal: true

require "spec_helper"
require "tempfile"

# Issue #1063: the core check path consumes the wire the single-file core
# parse lane retained (ExpFile#core_wire) instead of rebuilding the
# repository wire from the Ruby model. Models whose retained wire was
# invalidated by an edit, and models with no retained wire, keep the
# model-rebuild path.
RSpec.describe Expressir::Express::Checker do
  let(:source) do
    <<~EXPRESS
      SCHEMA wire_schema;
        ENTITY e SUBTYPE OF (ghost);
          x : STRING;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end

  let(:tempfile) do
    Tempfile.new(["wire", ".exp"]).tap do |file|
      file.write(source)
      file.close
    end
  end

  let(:path) { tempfile.path }

  before do
    skip "the core extension is unavailable" unless
      Expressir::Express::Core::NATIVE_AVAILABLE
  end

  after { tempfile.unlink }

  def signatures(notes)
    notes.map { |note| [note.id, note.severity, note.schema, note.message] }
  end

  # The wire JSON argument the core check received, captured by wrapping
  # the real extension call.
  def checked_wire_arguments(repository)
    seen = []
    allow(Expressir::Express::Core)
      .to receive(:check_model_hash_json)
      .and_wrap_original do |original, wire_json, dialect = nil|
        seen << wire_json
        original.call(wire_json, dialect)
      end
    described_class.new(repository, use_core: true).check
    seen
  end

  it "passes the retained per-file core wire to the core checker" do
    repository = Expressir::Express::Parser.from_files([path])
    file = repository.files.compact.first
    expect(file.core_wire).to be_a(String)

    seen = checked_wire_arguments(repository)

    expected = '{"_class":"Expressir::Model::Repository","files":[' \
               "#{file.core_wire}]}"
    expect(seen).to eq([expected])
  end

  it "passes a single parsed file's retained wire straight through" do
    file = Expressir::Express::Parser.from_file(path)
    expect(file.core_wire).to be_a(String)

    seen = checked_wire_arguments(file)

    expect(seen).to eq([file.core_wire])
  end

  it "checks the retained wire with the same findings as the Ruby walk" do
    repository = Expressir::Express::Parser.from_files([path])
    core = described_class.new(repository, use_core: true).check.notes
    ruby = described_class.new(repository, use_core: false).check.notes
    expect(core).not_to be_empty
    expect(signatures(core)).to eq(signatures(ruby))
  end

  it "checks a model with no retained wire through the rebuilt wire" do
    repository = Expressir::Express::Parser.from_exp(source)
    core = described_class.new(repository, use_core: true).check.notes
    ruby = described_class.new(repository, use_core: false).check.notes
    expect(core).not_to be_empty
    expect(signatures(core)).to eq(signatures(ruby))
  end

  it "falls back to the model when an attribute write invalidates the wire" do
    repository = Expressir::Express::Parser.from_files([path])
    file = repository.files.compact.first
    entity = file.schemas.first.entities.first
    entity.attributes.first.type =
      Expressir::Model::References::SimpleReference.new(id: "missing_type")

    expect(file.core_wire).to be_nil

    notes = described_class.new(repository, use_core: true).check.notes
    expect(notes.map(&:id)).to include(:check_unresolved_ref)
    unresolved = notes.find { |note| note.id == :check_unresolved_ref }
    expect(unresolved.message).to include("missing_type")
  end

  it "falls back to the model when a collection is edited in place" do
    repository = Expressir::Express::Parser.from_files([path])
    file = repository.files.compact.first
    schema = file.schemas.first
    schema.entities << Expressir::Model::Declarations::Entity.new(id: "e")

    notes = described_class.new(repository, use_core: true).check.notes
    expect(notes.map(&:id)).to include(:check_duplicate_declaration)
  end
end
