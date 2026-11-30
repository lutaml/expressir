# frozen_string_literal: true

require "spec_helper"
require "tempfile"

# The eengine `--flat -typeof` comment through the Shtolo pipeline:
# every longform entity carries a TYPEOF remark listing the entity,
# its supertype chain, and the SELECT types that admit any of them.
RSpec.describe Expressir::Express::Shtolo do
  let(:sources) do
    {
      "base" => <<~EXP,
        SCHEMA base_schema;
          ENTITY geometric_representation_item;
          END_ENTITY;
        END_SCHEMA;
      EXP
      "app" => <<~EXP,
        SCHEMA app_schema;
          USE FROM base_schema (geometric_representation_item);
          TYPE shape = SELECT (point, edge_curve);
          END_TYPE;
          ENTITY point
            SUBTYPE OF (geometric_representation_item);
          END_ENTITY;
          ENTITY edge_curve
            SUBTYPE OF (geometric_representation_item);
          END_ENTITY;
          ENTITY oriented_edge
            SUBTYPE OF (edge_curve);
          END_ENTITY;
        END_SCHEMA;
      EXP
    }
  end

  def longform(typeof: true)
    files = sources.map do |name, source|
      f = Tempfile.new(["#{name}9", ".exp"])
      f.write(source)
      f.close
      f
    end
    repository = Expressir::Express::Parser.from_files(files.map(&:path),
                                                       skip_references: true)
    files.each(&:unlink)
    root = repository.schemas.find { |s| s.id.casecmp("app_schema").zero? }
    Expressir::Express::Shtolo.new(root, repository, typeof: typeof).flatten.schema
  end

  def remark_of(entity)
    text = Array(entity.remarks).join(" ")
    Array(entity.remarks).find { |r| r.start_with?("TYPEOF") }
    _ = text
  end

  it "decorates entities with the schema-qualified typeof closure" do
    schema = longform
    point = schema.entities.find { |e| e.id.downcase == "point" }
    oriented = schema.entities.find { |e| e.id.downcase == "oriented_edge" }
    _ = schema.types.find { |t| t.id.downcase == "shape" }

    # the chain runs topmost first; the admitting SELECT joins
    expect(point.remarks.first)
      .to eq("TYPEOF => ('APP_SCHEMA.GEOMETRIC_REPRESENTATION_ITEM', " \
             "'APP_SCHEMA.POINT', 'APP_SCHEMA.SHAPE')")

    expect(oriented.remarks.first)
      .to eq("TYPEOF => ('APP_SCHEMA.GEOMETRIC_REPRESENTATION_ITEM', " \
             "'APP_SCHEMA.EDGE_CURVE', 'APP_SCHEMA.ORIENTED_EDGE', 'APP_SCHEMA.SHAPE')")
  end

  it "leaves entities untouched without the typeof option" do
    schema = longform(typeof: false)
    point = schema.entities.find { |e| e.id.downcase == "point" }
    expect(Array(point.remarks).none? { |r| r.start_with?("TYPEOF") }).to be(true)
  end
end
