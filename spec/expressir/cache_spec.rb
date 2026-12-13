# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# The parse-cache facade (expressir#845): a miss is nil, never an
# exception; only operational failures raise. All cases use real
# parsed models — the facade's contract is the round trip of the
# model itself.
CACHE_FACADE_SCHEMA = <<~EXP
  SCHEMA cache_test;
  ENTITY e;
    a : INTEGER;
  END_ENTITY;
  END_SCHEMA;
EXP

RSpec.describe Expressir::Cache do
  def parsed_model
    Expressir::Express::Parser.from_exp(CACHE_FACADE_SCHEMA, skip_references: true)
  end

  let(:cache_dir) { Dir.mktmpdir }
  let(:cache_file) { File.join(cache_dir, "cache.expc") }

  after { FileUtils.rm_r(cache_dir) if cache_dir }

  describe ".load" do
    it "returns nil when the cache is missing" do
      expect(described_class.load(cache_file)).to be_nil
    end

    it "returns the cached model after a store" do
      model = parsed_model
      described_class.store(cache_file, model)

      loaded = described_class.load(cache_file)

      expect(loaded.to_hash).to eq(model.to_hash)
    end

    it "returns nil for a corrupted cache" do
      described_class.store(cache_file, parsed_model)
      raw = File.binread(cache_file)
      File.binwrite(cache_file, raw[0, raw.bytesize / 2])

      expect(described_class.load(cache_file)).to be_nil
    end

    it "returns nil for a cache written by another expressir version" do
      Expressir::Express::Cache.to_file(cache_file, parsed_model, test_overwrite_version: "0.0.0")

      expect(described_class.load(cache_file)).to be_nil
    end
  end

  describe ".status" do
    it "reports each cache state" do
      expect(described_class.status(cache_file)).to eq(:missing)

      described_class.store(cache_file, parsed_model)
      expect(described_class.status(cache_file)).to eq(:ok)

      Expressir::Express::Cache.to_file(cache_file, parsed_model, test_overwrite_version: "0.0.0")
      expect(described_class.status(cache_file)).to eq(:stale)

      File.binwrite(cache_file, "not a cache")
      expect(described_class.status(cache_file)).to eq(:corrupt)
    end
  end

  describe ".fetch" do
    it "stores the block's model on a miss and returns it" do
      model = parsed_model
      yielded = 0

      result = described_class.fetch(cache_file) do
        yielded += 1
        model
      end

      expect(result).to equal(model)
      expect(yielded).to eq(1)
      expect(described_class.status(cache_file)).to eq(:ok)
    end

    it "returns the cached model without running the block on a hit" do
      described_class.store(cache_file, parsed_model)
      yielded = 0

      loaded = described_class.fetch(cache_file) do
        yielded += 1
        parsed_model
      end

      expect(loaded.schemas.first.id).to eq("cache_test")
      expect(yielded).to eq(0)
    end

    it "regenerates over a corrupted cache" do
      described_class.store(cache_file, parsed_model)
      File.binwrite(cache_file, "not a cache")

      model = described_class.fetch(cache_file) { parsed_model }

      expect(model.schemas.first.id).to eq("cache_test")
      expect(described_class.status(cache_file)).to eq(:ok)
    end
  end

  describe ".store" do
    it "writes atomically: no temporary file is left beside the cache" do
      described_class.store(cache_file, parsed_model)

      residues = Dir.glob(File.join(cache_dir, ".*.tmp"))
      expect(residues).to be_empty
    end

    it "raises Error and keeps the previous cache when the content cannot be encoded" do
      model = parsed_model
      described_class.store(cache_file, model)

      expect do
        described_class.store(cache_file, proc { :unencodable })
      end.to raise_error(Expressir::Cache::Error, /cannot write the cache/)

      expect(described_class.status(cache_file)).to eq(:ok)
      expect(described_class.load(cache_file).to_hash).to eq(model.to_hash)
      expect(Dir.glob(File.join(cache_dir, ".*.tmp"))).to be_empty
    end
  end

  describe ".invalidate" do
    it "removes an existing cache and reports it" do
      described_class.store(cache_file, parsed_model)

      expect(described_class.invalidate(cache_file)).to be(true)
      expect(described_class.status(cache_file)).to eq(:missing)
    end

    it "reports false when there is nothing to remove" do
      expect(described_class.invalidate(cache_file)).to be(false)
    end
  end
end
