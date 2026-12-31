# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "json"

# Header signature lines: lines beginning with `..` at the head of the
# HEADER section. Non-empty content is parsed and preserved verbatim
# (`Population#signature_lines`) and re-emitted by the writer; it is
# opaque text with no CMS/base64 verification. Bare `..` lines (the
# ditto marks in the ISO 10303-21:2016 annex examples) stay accepted
# and are not preserved.
RSpec.describe "Expressir::P21 header signature lines" do # rubocop:disable RSpec/DescribeClass
  def parse(source)
    Expressir::P21::Parser.parse(source)
  end

  let(:signed_source) do
    <<~P21
      ISO-10303-21;
      HEADER;
      .. MIIGpgYJKoZIhvcNAQcCoIIG//==
      ..
      .. signed by Jane Doe
      FILE_NAME('signed.stp','2026-01-01T00:00:00',('a'),('o'),'p','s','z');
      FILE_SCHEMA(('demo'));
      ENDSEC;
      DATA;
      #1=POINT(1.0);
      ENDSEC;
      END-ISO-10303-21;
    P21
  end

  it "parses non-empty signature lines in order and skips bare ones" do
    population = parse(signed_source)

    expect(population.signature_lines)
      .to eq(["MIIGpgYJKoZIhvcNAQcCoIIG//==", "signed by Jane Doe"])
    expect(population.header.keys).to eq(%w[FILE_NAME FILE_SCHEMA])
    expect(population.instances.keys).to eq(["#1"])
  end

  it "re-emits preserved signature lines before the header entities" do
    population = parse(signed_source)
    text = Expressir::P21::Writer.emit(population)

    expect(text).to include(
      "HEADER;\n.. MIIGpgYJKoZIhvcNAQcCoIIG//==\n.. signed by Jane Doe\n" \
      "FILE_NAME(",
    )
    reparsed = parse(text)
    expect(reparsed.signature_lines).to eq(population.signature_lines)
    expect(reparsed.header).to eq(population.header)
    expect(reparsed.instances).to eq(population.instances)
  end

  it "round-trips CRLF-delimited signature lines" do
    source = signed_source.gsub("\n", "\r\n")
    population = parse(source)

    expect(population.signature_lines)
      .to eq(["MIIGpgYJKoZIhvcNAQcCoIIG//==", "signed by Jane Doe"])
    expect(parse(Expressir::P21::Writer.emit(population)).signature_lines)
      .to eq(population.signature_lines)
  end

  it "leaves normal unsigned files without signature lines" do
    source = File.read(
      Expressir.root_path.join("spec/fixtures/p21/conformance/annex-h-0.p21"),
    )
    population = parse(source)

    expect(population.signature_lines).to be_empty
    expect(Expressir::P21::Writer.emit(population)).not_to include("\n..")
  end

  it "does not preserve bare ditto-style .. lines from the annex corpus" do
    population = parse(
      File.read(
        Expressir.root_path.join("spec/fixtures/p21/conformance/annex-e-0.p21"),
      ),
    )

    expect(population.signature_lines).to be_empty
    expect(population.header.keys).to eq(["FILE_SCHEMA"])
  end

  it "carries signature lines through the JSON interchange" do
    population = parse(signed_source)
    json = JSON.generate(Expressir::P21::Json.to_value(population))
    restored = Expressir::P21::Json.population(JSON.parse(json))

    expect(restored.signature_lines).to eq(population.signature_lines)
    expect(restored.header).to eq(population.header)
  end

  it "rejects a signature line without a line break before the header entity" do
    source = "ISO-10303-21;\nHEADER;\n.. payload FILE_NAME('n');\n" \
             "ENDSEC;\nDATA;\n#1=E(1);\nENDSEC;\nEND-ISO-10303-21;\n"

    expect { parse(source) }.to raise_error(StandardError)
  end
end
