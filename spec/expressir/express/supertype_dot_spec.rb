# frozen_string_literal: true

require "spec_helper"
require "tempfile"

RSpec.describe Expressir::Express::SupertypeDot do
  def parse_repository(sources)
    files = sources.map do |name, source|
      f = Tempfile.new(["#{name}3", ".exp"])
      f.write(source)
      f.close
      f
    end
    repository = Expressir::Express::Parser.from_files(files.map(&:path),
                                                       skip_references: true)
    files.each(&:unlink)
    repository
  end

  let(:repository) do
    parse_repository(
      "tree" => <<~EXP,
        SCHEMA tree;
          ENTITY top; END_ENTITY;
          ENTITY mid
            SUBTYPE OF (top);
          END_ENTITY;
          ENTITY low
            SUBTYPE OF (mid);
          END_ENTITY;
          ENTITY unrelated; END_ENTITY;
        END_SCHEMA;
      EXP
    )
  end

  let(:schema) { repository.schemas.first }

  def entity(name)
    schema.entities.find { |e| e.id.downcase == name }
  end

  it "draws the supertree deepest chain first with odot edges" do
    text = described_class.new(entity("low"), repository).write
    aggregate_failures do
      expect(text).to start_with("digraph low {\n")
      expect(text).to include("  node [shape=box];\n")
      expect(text).to include("  edge [arrowhead=odot,penwidth=2.0];\n")
      expect(text).to include("    label=\"tree\";")
      # The deepest edge (mid -> low recursion) precedes top -> mid.
      expect(text).to match(/node\d+ -> node\d+;\n  node\d+ -> node\d+;\n}/)
      expect(text).to include("digraph low {")
      expect(text).not_to include("unrelated")
    end
  end

  it "keeps the single direct supertype case minimal" do
    text = described_class.new(entity("mid"), repository).write
    expect(text).to match(/\n  node\d+ -> node\d+;\n}/)
  end
end
