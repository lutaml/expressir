# frozen_string_literal: true

require "spec_helper"
require "tempfile"

# M2: lazy access over a compiled set — nothing hydrates until a
# specific file is asked for.
RSpec.describe Expressir::Express::Core do
  before do
    skip "native extension not available" unless described_class::NATIVE_AVAILABLE
  end

  let(:artifact) do
    files = Array.new(2) do |i|
      f = Tempfile.new(["lazy#{i}", ".exp"])
      f.write("SCHEMA lazy#{i};\nENTITY e#{i}; x : STRING; END_ENTITY;\nEND_SCHEMA;\n")
      f.close
      f
    end
    path = File.join(Dir.mktmpdir("lazy"), "set.exscs")
    Expressir::Express::Parser.from_files(files.map(&:path), compiled_set: path)
    files.each(&:unlink)
    path
  end

  it "lists wire paths without hydrating models" do
    set = described_class.lazy_set(artifact)
    paths = set.wire_paths
    aggregate_failures do
      expect(paths.size).to eq(2)
      expect(paths).to all(match(/\.exp\z/))
    end
  end

  it "hydrates one file on demand" do
    set = described_class.lazy_set(artifact)
    target = set.wire_paths.first
    _wire_path, model = set.hydrate_one(target)
    expect(model.schemas.first.id).to eq("lazy0")
  end

  it "raises for a wire path outside the set" do
    set = described_class.lazy_set(artifact)
    expect { set.hydrate_one("/nonexistent.exp") }
      .to raise_error(RuntimeError, /not in compiled set/)
  end

  it "returns typed RemarkUnit value objects from scan_remarks" do
    source = <<~EXP
      SCHEMA demo;
        ENTITY e;
          x : STRING; -- tagged -- remark
        END_ENTITY;
      END_SCHEMA;
    EXP
    units = described_class.scan_remarks(source)
    aggregate_failures do
      expect(units).not_to be_empty
      expect(units).to all(be_a(Expressir::Core::RemarkUnit))
      remark = units.first
      expect(remark.position).to be_a(Integer)
      expect(remark.end_position).to be > remark.position
      expect(remark.line).to be_a(Integer)
      expect(remark.text).to be_a(String)
      expect(remark.format).to be_a(String)
    end
  end

  it "returns typed CheckNote value objects from check_model_hash" do
    source = <<~EXP
      SCHEMA a;
      ENTITY e SUBTYPE OF (ghost);
        x : STRING;
      END_ENTITY;
      END_SCHEMA;
    EXP
    wire = described_class.parse_to_model_hash(source, "a.exp")
    notes = described_class.check_model_hash(wire)
    aggregate_failures do
      expect(notes).not_to be_empty
      expect(notes).to all(be_a(Expressir::Core::CheckNote))
      note = notes.first
      expect(note.id).to be_a(String)
      expect(note.severity).to be_a(String)
      expect(note.message).to be_a(String)
    end
  end

  it "checks a serialized wire JSON string through check_model_hash_json" do
    source = <<~EXP
      SCHEMA a;
      ENTITY e SUBTYPE OF (ghost);
        x : STRING;
      END_ENTITY;
      END_SCHEMA;
    EXP
    wire = described_class.parse_to_model_hash(source, "a.exp")
    wire_json = JSON.generate(wire)
    signatures = lambda do |notes|
      notes.map { |n| [n.id, n.severity, n.schema, n.message] }
    end
    notes = described_class.check_model_hash_json(wire_json)
    aggregate_failures do
      expect(notes).not_to be_empty
      expect(notes).to all(be_a(Expressir::Core::CheckNote))
      expect(signatures.call(notes))
        .to eq(signatures.call(described_class.check_model_hash(wire)))
    end
  end

  it "re-parses edits through the incremental session with the full-parse wire" do
    skip "incremental session API unavailable" unless described_class.incremental_session_available?

    source = "SCHEMA demo;\nENTITY point;\n  x : REAL;\nEND_ENTITY;\nEND_SCHEMA;\n"
    session = Expressir::Core::IncrementalSession.new(source, "demo.exp", false)
    expect(session.wire)
      .to eq(Expressir::Core.parse_to_model_resolved_hash(source, "demo.exp", false))

    edited = source.sub("x : REAL;", "x : INTEGER;")
    wire = session.apply_edit(source.index("x : REAL;"), "x : REAL;".bytesize,
                              "x : INTEGER;".bytesize, edited)
    expect(wire)
      .to eq(Expressir::Core.parse_to_model_resolved_hash(edited, "demo.exp", false))
  end

  it "hydrates the incremental session tree into the attached model" do
    skip "incremental attached API unavailable" unless described_class.incremental_attached_available?

    source = "SCHEMA demo;\n-- note\nENTITY point;\n  x : REAL;\nEND_ENTITY;\nEND_SCHEMA;\n"
    session = Expressir::Core::IncrementalSession.new(source, "demo.exp", false)
    expect(session.has_tree?).to be(true)
    expect(session.attached.to_hash)
      .to eq(Expressir::Core.parse_to_model_attached(source, "demo.exp", false).to_hash)

    edited = source.sub("x : REAL;", "x : INTEGER;")
    model = session.apply_edit_attached(source.index("x : REAL;"),
                                        "x : REAL;".bytesize,
                                        "x : INTEGER;".bytesize, edited)
    expect(model.to_hash)
      .to eq(Expressir::Core.parse_to_model_attached(edited, "demo.exp", false).to_hash)
    expect(session.has_tree?).to be(true)
  end

  it "drops the session tree after a failed edit and recovers on the next" do
    skip "incremental attached API unavailable" unless described_class.incremental_attached_available?

    source = "SCHEMA demo;\nENTITY point;\n  x : REAL;\nEND_ENTITY;\nEND_SCHEMA;\n"
    session = Expressir::Core::IncrementalSession.new(source, "demo.exp", false)
    offset = source.index("x : REAL;")
    broken = source.sub("x : REAL;", "x : ;")
    expect do
      session.apply_edit_attached(offset, "x : REAL;".bytesize,
                                  "x : ;".bytesize, broken)
    end.to raise_error(StandardError)
    expect(session.has_tree?).to be(false)

    fixed = broken.sub("x : ;", "x : INTEGER;")
    model = session.apply_edit_attached(offset, "x : ;".bytesize,
                                        "x : INTEGER;".bytesize, fixed)
    expect(model.schemas.map(&:id)).to eq(["demo"])
    expect(model.schemas.first.entities.first.attributes.first.type)
      .to be_a(Expressir::Model::DataTypes::Integer)
    expect(session.has_tree?).to be(true)
  end
end
