# frozen_string_literal: true

require "spec_helper"
require "tempfile"

RSpec.describe Expressir::Express::PatchSchema do
  def parse_source(source)
    file = Tempfile.new(["patchbase6", ".exp"])
    file.write(source)
    file.close
    repository = Expressir::Express::Parser.from_file(file.path, skip_references: true)
    file.unlink
    repository
  end

  let(:repository) do
    parse_source(<<~EXP)
      SCHEMA patch_base;
        CONSTANT keep_me : INTEGER := 1;
          drop_me : INTEGER := 2;
        END_CONSTANT;
        TYPE old_name = STRING; END_TYPE;
        ENTITY replace_me;
          a : STRING;
        END_ENTITY;
        ENTITY survivor;
          b : INTEGER;
        END_ENTITY;
        FUNCTION old_fn : INTEGER; RETURN(1); END_FUNCTION;
      END_SCHEMA;
    EXP
  end
  let(:schema) { repository.schemas.first }

  def names(schema, collection)
    schema.public_send(collection).map { |d| d.id.downcase }
  end

  it "deletes, renames and replaces declarations in patch order" do
    patch = <<~PATCH
      PATCH_SCHEMA the_patch TARGET patch_base;
        DELETE CONSTANT drop_me;
        RENAME TYPE old_name AS new_name;
        ENTITY replace_me;
          a : STRING;
          b : INTEGER;
        END_ENTITY;
      END_PATCH_SCHEMA;
    PATCH
    described_class.apply(repository, patch)
    aggregate_failures do
      expect(names(schema, :constants)).to eq(%w[keep_me])
      expect(names(schema, :types)).to eq(%w[new_name])
      expect(names(schema, :entities)).to eq(%w[replace_me survivor])
      expect(schema.entities.find { |e| e.id.downcase == "replace_me" }.attributes.length).to eq(2)
    end
  end

  it "supports the plain SCHEMA patch form and CONSTANT replacement" do
    patch = <<~PATCH
      SCHEMA patch_base;
        CONSTANT keep_me : INTEGER := 42;
      END_SCHEMA;
    PATCH
    described_class.apply(repository, patch)
    expect(schema.constants.find { |c| c.id.downcase == "keep_me" }
      .expression.to_s).to include("42")
  end

  it "adds declarations the base does not carry" do
    patch = <<~PATCH
      PATCH_SCHEMA p TARGET patch_base;
        ENTITY brand_new;
          c : REAL;
        END_ENTITY;
      END_PATCH_SCHEMA;
    PATCH
    described_class.apply(repository, patch)
    expect(names(schema, :entities)).to include("brand_new")
  end

  it "raises when a DELETE target is missing (the eengine behavior)" do
    patch = <<~PATCH
      PATCH_SCHEMA p TARGET patch_base;
        DELETE ENTITY no_such;
      END_PATCH_SCHEMA;
    PATCH
    expect { described_class.apply(repository, patch) }
      .to raise_error(described_class::Error, /no_such was not found/)
  end

  it "ignores strings and comments when scanning patch bodies" do
    repository_str = parse_source(<<~EXP)
      SCHEMA patch_str;
        ENTITY tricky;
          a : STRING;
        END_ENTITY;
      END_SCHEMA;
    EXP
    patch = <<~PATCH
      (* a comment mentioning DELETE ENTITY fake; *)
      PATCH_SCHEMA p TARGET patch_str;
        DELETE ENTITY tricky;
      END_PATCH_SCHEMA;
    PATCH
    described_class.apply(repository_str, patch)
    expect(names(repository_str.schemas.first, :entities)).to be_empty
  end
end
