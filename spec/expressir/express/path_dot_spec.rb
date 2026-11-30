# frozen_string_literal: true

require "spec_helper"
require "tempfile"

RSpec.describe Expressir::Express::PathDot do
  def parse_repository(sources)
    files = sources.map do |name, source|
      f = Tempfile.new(["#{name}4", ".exp"])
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
      "chain" => <<~EXP,
        SCHEMA chain;
          ENTITY part;
            id : STRING;
          END_ENTITY;
          ENTITY assembly;
            components : SET OF part;
          END_ENTITY;
          ENTITY relation;
            left : part;
            right : part;
          END_ENTITY;
          ENTITY super_part
            SUBTYPE OF (part);
          END_ENTITY;
          TYPE shape = SELECT (part, assembly); END_TYPE;
          ENTITY shaped;
            form : shape;
          END_ENTITY;
        END_SCHEMA;
      EXP
    )
  end

  let(:schema) { repository.schemas.first }

  def entity(name)
    schema.entities.find { |e| e.id.downcase == name }
  end

  it "connects through an aggregate attribute" do
    text = described_class.new(schema, %w[assembly part], repository).write
    aggregate_failures do
      expect(text).to include("// Paths:\n//   components[i] assembly part\n//   \n")
      expect(text).to include("assembly -> part [label=\"components[i]\"];\n")
      # eengine pushes resolved declarations onto the front, so the
      # digraph names the LAST requested entity.
      expect(text).to include("digraph part_path {")
    end
  end

  it "connects through a direct attribute" do
    text = described_class.new(schema, %w[relation part], repository).write
    expect(text).to include("relation -> part [label=\"left\"];\n")
  end

  it "connects through the subtype relation" do
    text = described_class.new(schema, %w[part super_part], repository).write
    aggregate_failures do
      expect(text).to include("// Paths:\n//   :sub part super_part\n//   \n")
      expect(text).to include("part -> super_part [label=\"sub\"];\n")
    end
  end

  it "walks a SELECT chain through the select type" do
    text = described_class.new(schema, %w[shaped part], repository).write
    aggregate_failures do
      expect(text).to include("//   form shaped shape\n")
      expect(text).to include("//   :select shape part\n")
      expect(text).to include("shaped -> shape [label=\"form\"];\n")
      expect(text).to include("shape -> part\n")
      # select types render ovals
      expect(text).to include("shape [shape=oval];")
    end
  end
end
