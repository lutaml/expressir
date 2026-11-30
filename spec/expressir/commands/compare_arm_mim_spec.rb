# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Expressir::Commands::CompareArmMim do
  let(:arm_base) do
    <<~EXPRESS
      SCHEMA arm_base;
        ENTITY widget_a;
          size : INTEGER;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end

  let(:arm_revised) do
    <<~EXPRESS
      SCHEMA arm_base;
        ENTITY widget_a;
          size : INTEGER;
          label : STRING;
        END_ENTITY;
        ENTITY widget_b;
          code : INTEGER;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end

  let(:mim_base) do
    <<~EXPRESS
      SCHEMA mim_base;
        TYPE old_code = INTEGER;
        END_TYPE;
        ENTITY mapped_a;
          ref : STRING;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end

  let(:mim_revised) do
    <<~EXPRESS
      SCHEMA mim_base;
        ENTITY mapped_a;
          ref : STRING;
        END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end

  def write(dir, name, text)
    path = File.join(dir, name)
    File.write(path, text)
    path
  end

  # The XML assembly rides Moxml (adapter-dependent on this box), so
  # the adapter-free proof covers the report semantics and the
  # section vocabulary the serializer consumes.
  def reports(dir)
    base_arm = write(dir, "arm_base.exp", arm_base)
    rev_arm = write(dir, "arm_rev.exp", arm_revised)
    base_mim = write(dir, "mim_base.exp", mim_base)
    rev_mim = write(dir, "mim_rev.exp", mim_revised)
    cmd = described_class.new({})
    [cmd.report_pair(base_arm, rev_arm), cmd.report_pair(base_mim, rev_mim)]
  end

  it "computes the arm and mim reports independently" do
    Dir.mktmpdir do |dir|
      arm, mim = reports(dir)
      aggregate_failures do
        expect(arm.additions.modified_objects.map(&:name)).to eq(%w[widget_b])
        # the entity-level delta plus its attribute-level delta
        expect(arm.modifications.modified_objects.map(&:name))
          .to eq(%w[widget_a arm_base.widget_a.label])
        expect(arm.deletions.modified_objects).to be_empty

        expect(mim.deletions.modified_objects.map(&:name)).to eq(%w[old_code])
        expect(mim.additions.modified_objects).to be_empty
        expect(mim.modifications.modified_objects).to be_empty
      end
    end
  end

  it "serializes under the arm./mim. section vocabulary" do
    aggregate_failures do
      expect(described_class::SECTIONS).to eq(%w[additions modifications deletions])
      expect(described_class::PREFIXES).to eq(%w[arm mim])
    end
  end
end
