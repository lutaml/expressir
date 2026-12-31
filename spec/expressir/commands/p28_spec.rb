# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "tmpdir"
require "zip"

# TODO.p28/05: `expressir p28` CLI faces over the configured binding —
# xsd derivation with a clause 10 configuration, uos emit, uos parse.
RSpec.describe Expressir::Commands::P28 do
  def fixtures_dir
    File.expand_path("../../fixtures/p28", __dir__)
  end

  def run_cli(*args)
    expect { Expressir::Cli.start(args) }.to output.to_stdout
  end

  def canonical(population)
    population.instances.to_h do |pid, record|
      [pid, record.is_a?(Expressir::P21::ComplexRecord) ? record : record.params]
    end
  end

  it "derives the configured XSD with --configuration" do
    Dir.mktmpdir("p28-xsd") do |dir|
      out = File.join(dir, "configured.xsd")
      run_cli("p28", "xsd", File.join(fixtures_dir, "configured_demo.exp"),
              "--configuration",
              File.join(fixtures_dir, "configured_demo.config.xml"),
              "--output", out)
      xsd = File.read(out)
      expect(xsd).to include('targetNamespace="urn:example:p28:configured"')
      expect(xsd).to include('name="Consignment"')
      expect(xsd).to include('name="road"')
      expect(xsd).to include('<xs:restriction base="xs:Name">')
    end
  end

  it "derives the default binding without a configuration" do
    Dir.mktmpdir("p28-xsd-default") do |dir|
      out = File.join(dir, "default.xsd")
      run_cli("p28", "xsd", File.join(fixtures_dir, "translation_demo.exp"),
              "--output", out)
      xsd = File.read(out)
      expect(xsd).to include('extension base="exp:Entity"')
      expect(xsd).to include('name="Translation"')
    end
  end

  it "emits a configured uos from a Part 21 population" do
    Dir.mktmpdir("p28-emit") do |dir|
      out = File.join(dir, "configured.uos.xml")
      run_cli("p28", "emit",
              File.join(fixtures_dir, "configured_demo.exp"),
              File.join(fixtures_dir, "configured_demo.p21"),
              "--configuration",
              File.join(fixtures_dir, "configured_demo.config.xml"),
              "--id", "expdata01", "--schema-ref", "exp01",
              "--configuration-ref", "conf1", "--prefix", "own",
              "--output", out)
      xml = File.read(out)
      expect(xml).to include('<own:Consignment id="id3" Name="box">')
      expect(xml).to include("<Stops>id2</Stops>")
      expect(xml).to include('<own:Place id="id4" road="Home Rd">')
    end
  end

  it "parses a configured uos into Part 21 text" do
    Dir.mktmpdir("p28-parse") do |dir|
      uos = File.join(dir, "configured.uos.xml")
      run_cli("p28", "emit",
              File.join(fixtures_dir, "configured_demo.exp"),
              File.join(fixtures_dir, "configured_demo.p21"),
              "--configuration",
              File.join(fixtures_dir, "configured_demo.config.xml"),
              "--id", "expdata01", "--schema-ref", "exp01",
              "--configuration-ref", "conf1", "--prefix", "own",
              "--output", uos)

      p21_path = File.join(dir, "roundtrip.p21")
      run_cli("p28", "parse",
              File.join(fixtures_dir, "configured_demo.exp"), uos,
              "--configuration",
              File.join(fixtures_dir, "configured_demo.config.xml"),
              "--output", p21_path)
      parsed = Expressir::P21::Parser.parse(File.read(p21_path))
      original = Expressir::P21::Parser.parse(
        File.read(File.join(fixtures_dir, "configured_demo.p21")),
      )
      expect(canonical(parsed)).to eq(canonical(original))
    end
  end

  it "emits a .stpz archive when parse runs with --stpz" do
    Dir.mktmpdir("p28-parse-stpz") do |dir|
      uos = File.join(dir, "configured.uos.xml")
      run_cli("p28", "emit",
              File.join(fixtures_dir, "configured_demo.exp"),
              File.join(fixtures_dir, "configured_demo.p21"),
              "--configuration",
              File.join(fixtures_dir, "configured_demo.config.xml"),
              "--id", "expdata01", "--schema-ref", "exp01",
              "--configuration-ref", "conf1", "--prefix", "own",
              "--output", uos)

      stpz = File.join(dir, "roundtrip.stpz")
      run_cli("p28", "parse",
              File.join(fixtures_dir, "configured_demo.exp"), uos,
              "--configuration",
              File.join(fixtures_dir, "configured_demo.config.xml"),
              "--stpz", "--output", stpz)

      archive = Expressir::P21::Archive.read(stpz)
      expect(archive.entries).to be_empty
      parsed = Expressir::P21::Parser.parse_file(stpz)
      original = Expressir::P21::Parser.parse(
        File.read(File.join(fixtures_dir, "configured_demo.p21")),
      )
      expect(canonical(parsed)).to eq(canonical(original))
    end
  end

  it "reads a .stpz population archive in emit" do
    Dir.mktmpdir("p28-emit-stpz") do |dir|
      stpz = File.join(dir, "configured.stpz")
      Zip::File.open(stpz, create: true) do |zip|
        zip.get_output_stream("ISO-10303.p21") do |stream|
          stream.write(
            File.read(File.join(fixtures_dir, "configured_demo.p21")),
          )
        end
      end
      out = File.join(dir, "configured.uos.xml")
      run_cli("p28", "emit",
              File.join(fixtures_dir, "configured_demo.exp"), stpz,
              "--configuration",
              File.join(fixtures_dir, "configured_demo.config.xml"),
              "--id", "expdata01", "--schema-ref", "exp01",
              "--configuration-ref", "conf1", "--prefix", "own",
              "--output", out)
      xml = File.read(out)
      expect(xml).to include('<own:Consignment id="id3" Name="box">')
    end
  end
end
