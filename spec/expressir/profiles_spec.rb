# frozen_string_literal: true

require "spec_helper"
require "expressir"

RSpec.describe Expressir::Profiles do
  it "lists the shipped vertical profiles" do
    expect(described_class.names).to eq(%w[ap242 dpp-espr ifc])
  end

  it "loads every manifest with the required declarations" do
    described_class.all.each do |manifest|
      manifest_id = File.basename(manifest.path, ".yaml")
      aggregate_failures do
        expect(manifest.id).to eq(manifest_id)
        expect(manifest.title).not_to be_empty
        expect(manifest.dialect).to eq("10303-11:2004")
        expect(manifest.standards).not_to be_empty
        expect(manifest.check_ids).to include(
          "iso-10303-11-semantic", "iso-10303-11-dialect",
          "p21-conformance", "p28-xsd-uos", "interop-exports",
          "validation-receipt", "expected-artifacts"
        )
        expect(manifest.artifacts.map { |artifact| artifact["format"] })
          .to include(
            "json_schema", "owl", "shacl", "jsonld_context",
            "p28_xsd", "validation_receipt"
          )
        expect(manifest.boundaries).not_to be_empty
        expect(manifest.corpus_env).to start_with("EXPRESSIR_")
      end
      manifest.fixture_schemas.each do |path|
        expect(Expressir.root_path.join(path)).to exist
      end
      manifest.fixture_populations.each do |path|
        expect(Expressir.root_path.join(path)).to exist
      end
    end
  end

  it "declares the DPP/ESPR standards, 2027 milestone and boundaries" do
    dpp = described_class.load("dpp-espr")
    battery = dpp.standards.find { |s| s["id"] == "BATTERY-2023-1542" }
    aggregate_failures do
      expect(dpp.standard_ids).to include(
        "ESPR-2024-1781", "BATTERY-2023-1542", "ISO-10303-242-2025"
      )
      expect(battery["milestone"]).to include("2027-02-18")
      expect(dpp.roadmap.map { |item| item["id"] })
        .to include("battery-passport-2027")
      expect(dpp.boundaries.join).to include("Not a regulatory certification")
      expect(dpp.boundaries.join).to include("No geometry")
    end
  end

  it "declares the AP242 ed4/ed5 roadmap and boundaries" do
    ap242 = described_class.load("ap242")
    aggregate_failures do
      expect(ap242.standard_ids)
        .to include("ISO-10303-242-2025", "ISO-10303-242-ED5")
      expect(ap242.roadmap.map { |item| item["id"] })
        .to include("ap242-ed4", "ap242-ed5")
      expect(ap242.boundaries.join).to include("No geometry")
      expect(ap242.boundaries.join).to include("Edition 5 is not published")
    end
  end

  it "declares the IFC 4.x/5 and IDS 1.0 scope note" do
    ifc = described_class.load("ifc")
    aggregate_failures do
      expect(ifc.standard_ids)
        .to include("IFC-4.3", "IFC-4.4", "IFC-5", "IDS-1.0")
      expect(ifc.boundaries.join).to include("IDS 1.0 is out of scope")
      expect(ifc.roadmap.map { |item| item["id"] })
        .to include("ifc-4.4", "ifc-5", "ids-1.1-2.0")
    end
  end

  it "raises InvalidOptionError for an unknown profile" do
    expect { described_class.load("nope") }
      .to raise_error(Expressir::InvalidOptionError, /nope/)
  end
end
