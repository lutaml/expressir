# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "tmpdir"
require "fileutils"
require "stringio"
require "zip"

# ISO 10303-21 Annex A.4 transport for compressed archive content
# (`.stpz`): the ZIP archive's root entry is `ISO-10303.p21`; other
# entries are subsidiaries resolved relative to the referencing
# entry's directory.
RSpec.describe Expressir::P21::Archive do
  let(:dir) { Dir.mktmpdir("p21-archive") }

  let(:exchange_text) do
    File.read(Expressir.root_path.join("spec/fixtures/p21/conformance/annex-i-0.p21"))
  end

  let(:population) { Expressir::P21::Parser.parse(exchange_text) }

  after { FileUtils.rm_rf(dir) }

  # Build a real ZIP fixture independently of the library's writer.
  def archive_path(files)
    path = File.join(dir, "fixture.stpz")
    Zip::File.open(path, create: true) do |zip|
      files.each do |name, content|
        zip.get_output_stream(name) { |stream| stream.write(content) }
      end
    end
    path
  end

  def expect_same_population(actual, expected)
    expect(actual.header).to eq(expected.header)
    expect(actual.signature_lines).to eq(expected.signature_lines)
    expect(actual.instances).to eq(expected.instances)
    expect(actual.sections).to eq(expected.sections)
    expect(actual.anchors).to eq(expected.anchors)
    expect(actual.references).to eq(expected.references)
  end

  describe "reading" do
    it "reads a .stpz archive built by rubyzip through Parser.parse_file" do
      path = archive_path("ISO-10303.p21" => exchange_text)

      expect_same_population(Expressir::P21::Parser.parse_file(path), population)
      expect(described_class.read(path).root).to eq(exchange_text)
      expect_same_population(
        Expressir::P21::Parser.parse(File.binread(path)), population
      )
    end

    it "exposes subsidiary entries and resolves relative entry paths" do
      binary = "\x00\xFF\x10".b
      path = archive_path(
        "ISO-10303.p21" => exchange_text,
        "second_floor.ifc" => "second floor",
        "sub/third.stp" => "<third/>",
        "picture.bin" => binary,
      )
      archive = described_class.read(path)

      expect(archive.entries.keys).to contain_exactly(
        "second_floor.ifc", "sub/third.stp", "picture.bin"
      )
      expect(archive.entry("ISO-10303.p21")).to eq(exchange_text)
      expect(archive.entry("second_floor.ifc")).to eq("second floor")
      expect(archive.entry("picture.bin")).to eq(binary)
      expect(archive.entry("third.stp", relative_to: "sub/root.p21"))
        .to eq("<third/>")
      expect(archive.resolve("./sub/../second_floor.ifc"))
        .to eq("second_floor.ifc")
      expect(archive.entry?("second_floor.ifc")).to be(true)
      expect(archive.entry?("absent.stp")).to be(false)
    end

    it "raises MissingEntryError for an absent subsidiary" do
      path = archive_path("ISO-10303.p21" => exchange_text)
      archive = described_class.read(path)

      expect { archive.entry("absent.stp") }
        .to raise_error(Expressir::P21::MissingEntryError,
                        /absent\.stp not found in archive/)
    end

    it "rejects relative paths that escape the archive" do
      path = archive_path(
        "ISO-10303.p21" => exchange_text,
        "sub/third.stp" => "<third/>",
      )
      archive = described_class.read(path)

      expect { archive.resolve("../outside") }
        .to raise_error(Expressir::P21::PathEscapeError, /escapes the archive/)
      expect { archive.resolve("sub/../../outside") }
        .to raise_error(Expressir::P21::PathEscapeError)
      expect { archive.resolve("/absolute") }
        .to raise_error(Expressir::P21::PathEscapeError, /absolute/)
      expect { archive.entry("sub/../../outside") }
        .to raise_error(Expressir::P21::PathEscapeError)
    end

    it "raises MissingRootError when ISO-10303.p21 is absent at archive root" do
      path = archive_path(
        "first_floor.ifc" => "first",
        "sub/second.stp" => "second",
      )

      expect { described_class.read(path) }
        .to raise_error(Expressir::P21::MissingRootError) do |error|
          expect(error.message).to include("missing ISO-10303.p21")
          expect(error.message).to include("first_floor.ifc")
        end
    end

    it "does not accept a master directory nested in a subdirectory" do
      path = archive_path("nested/ISO-10303.p21" => exchange_text)

      expect { described_class.read(path) }
        .to raise_error(Expressir::P21::MissingRootError)
    end

    it "raises MissingRootError for an empty archive" do
      path = archive_path({})

      expect { described_class.read(path) }
        .to raise_error(Expressir::P21::MissingRootError,
                        /missing ISO-10303\.p21 at archive root$/)
    end

    it "raises InvalidArchiveError for non-ZIP bytes" do
      expect { described_class.from_bytes("not a zip archive") }
        .to raise_error(Expressir::P21::InvalidArchiveError,
                        /invalid ZIP archive/)
    end

    it "raises InvalidArchiveError for a truncated archive" do
      path = archive_path("ISO-10303.p21" => exchange_text)
      truncated = File.binread(path).byteslice(0, 40)

      expect { described_class.from_bytes(truncated) }
        .to raise_error(Expressir::P21::InvalidArchiveError)
    end

    it "raises InvalidArchiveError for a .stpz path that is not a ZIP" do
      path = File.join(dir, "bad.stpz")
      File.binwrite(path, "not a zip archive")

      expect { Expressir::P21::Parser.parse_file(path) }
        .to raise_error(Expressir::P21::InvalidArchiveError,
                        /not a ZIP archive/)
    end
  end

  describe "writing" do
    it "emits a .stpz archive from a population with named entries" do
      binary = "\x00\xFF\x10".b
      bytes = Expressir::P21::Writer.emit_archive(
        population,
        entries: { "second_floor.ifc" => "second floor",
                   "sub/data.bin" => binary },
      )

      Zip::File.open_buffer(StringIO.new(bytes)) do |zip|
        expect(zip.entries.map(&:name)).to contain_exactly(
          "ISO-10303.p21", "second_floor.ifc", "sub/data.bin"
        )
      end

      archive = described_class.from_bytes(bytes)
      expect_same_population(archive.population, population)
      expect(archive.entries["second_floor.ifc"]).to eq("second floor".b)
      expect(archive.entries["sub/data.bin"]).to eq(binary)
    end

    it "round-trips parse -> write archive -> parse with value parity" do
      entries = { "second_floor.ifc" => "second floor" }
      first = Expressir::P21::Writer.emit_archive(population, entries: entries)
      second = Expressir::P21::Writer.emit_archive(
        population, entries: { "second_floor.ifc" => "second floor" }
      )

      expect(second).to eq(first)
      expect_same_population(Expressir::P21::Parser.parse(first), population)
    end

    it "is byte-identical regardless of subsidiary entry insertion order" do
      first = Expressir::P21::Writer.emit_archive(
        population, entries: { "b.txt" => "b", "a.txt" => "a" }
      )
      second = Expressir::P21::Writer.emit_archive(
        population, entries: { "a.txt" => "a", "b.txt" => "b" }
      )

      expect(second).to eq(first)
    end

    it "writes the archive to a file and reads it back" do
      path = File.join(dir, "out.stpz")
      described_class.build(
        root: Expressir::P21::Writer.emit(population),
        entries: { "second_floor.ifc" => "second floor" },
      ).write(path)

      expect_same_population(
        Expressir::P21::Parser.parse_file(path), population
      )
      expect(described_class.read(path).entries["second_floor.ifc"])
        .to eq("second floor".b)
    end

    it "builds from a population or root text, but not both" do
      from_population = described_class.build(population: population)
      from_root = described_class.build(
        root: Expressir::P21::Writer.emit(population),
      )

      expect(from_population.to_zip).to eq(from_root.to_zip)
      expect { described_class.build(population: population, root: exchange_text) }
        .to raise_error(ArgumentError, /not both/)
      expect { described_class.build }
        .to raise_error(ArgumentError, /required/)
    end

    it "reserves the master directory name and rejects escaping entry names" do
      expect do
        described_class.build(
          root: exchange_text, entries: { "ISO-10303.p21" => "other" },
        )
      end.to raise_error(Expressir::P21::ArchiveError, /reserved/)
      expect do
        described_class.build(root: exchange_text, entries: { "../evil" => "x" })
      end.to raise_error(Expressir::P21::PathEscapeError)
      expect do
        described_class.build(root: exchange_text, entries: { "/abs" => "x" })
      end.to raise_error(Expressir::P21::PathEscapeError)
      expect do
        described_class.build(root: exchange_text, entries: { "" => "x" })
      end.to raise_error(Expressir::P21::PathEscapeError)
    end
  end
end
