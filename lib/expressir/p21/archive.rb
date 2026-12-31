# frozen_string_literal: true

module Expressir
  module P21
    # Raised for Part 21 archive (`.stpz`) transport failures.
    class ArchiveError < Expressir::Error; end

    # The bytes are not a readable ZIP archive.
    class InvalidArchiveError < ArchiveError; end

    # The archive carries no `ISO-10303.p21` entry at its root.
    class MissingRootError < ArchiveError; end

    # A named subsidiary entry is absent from the archive.
    class MissingEntryError < ArchiveError; end

    # A relative entry path addresses a location outside the archive.
    class PathEscapeError < ArchiveError; end

    # ISO 10303-21 Annex A.4 transport for compressed archive content
    # (`.stpz`): a ZIP archive whose root entry, `ISO-10303.p21`, is an
    # exchange structure; any other entries are subsidiaries (further
    # exchange structures, nested archives, or ancillary data).
    #
    # Entry paths are resolved relative to the referencing entry's
    # directory and may not escape the archive (Annex A.4: "No relative
    # address shall address a file outside the archive"). Annex A.4
    # names the root file; `entries` exposes the subsidiaries as raw
    # bytes so ancillary binary files survive a read/write round trip.
    class Archive
      ROOT_NAME = "ISO-10303.p21"

      # Local file header, empty archive, and spanned archive signatures.
      ZIP_MAGICS = ["PK\x03\x04".b, "PK\x05\x06".b, "PK\x07\x08".b].freeze

      # Fixed entry timestamp: the same root and entries always produce
      # the same archive bytes (1980-01-01, the DOS epoch).
      ENTRY_TIME = Time.utc(1980, 1, 1).freeze

      attr_reader :root, :entries

      class << self
        # True when the bytes start with a ZIP archive signature.
        def zip?(source)
          return false unless source.is_a?(String)

          head = source.byteslice(0, 4)
          return false if head.nil?

          ZIP_MAGICS.any? { |magic| head.b.start_with?(magic) }
        end

        # Read a `.stpz` archive from a file path.
        def read(path)
          from_bytes(File.binread(path), label: path)
        end

        # Read a `.stpz` archive from bytes. Raises InvalidArchiveError
        # for malformed ZIP content and MissingRootError when no
        # `ISO-10303.p21` entry sits at the archive root.
        def from_bytes(bytes, label: "archive")
          entries = {}
          root = nil
          each_entry(bytes, label) do |name, content|
            if name == ROOT_NAME
              if root
                raise InvalidArchiveError,
                      "#{label}: duplicate #{ROOT_NAME} entry"
              end
              root = content
            else
              entries[name] = content
            end
          end
          raise_missing_root!(label, entries) unless root

          new(root: decode_root(root), entries: entries)
        end

        # Build an archive from a population (emitted by the
        # deterministic writer) or from exchange-structure text, with
        # optional named subsidiary entries (`name => bytes/string`).
        def build(population: nil, root: nil, entries: {})
          if population && root
            raise ArgumentError, "give population or root, not both"
          end

          root ||= Writer.emit(population) if population
          raise ArgumentError, "root text or population required" unless root

          new(root: root, entries: entries)
        end

        # Resolve an entry path against the directory of `relative_to`
        # within the archive. `.` segments are dropped, `..` pops a
        # segment, and any path that would leave the archive raises
        # PathEscapeError.
        def resolve(name, relative_to: ROOT_NAME)
          path = name.to_s
          if path.start_with?("/")
            raise PathEscapeError, "absolute entry path: #{name}"
          end

          base = relative_to.to_s.split("/")
          base.pop
          resolved = []
          (base + path.split("/")).each do |segment|
            next if segment.empty? || segment == "."

            if segment == ".."
              if resolved.empty?
                raise PathEscapeError, "entry path escapes the archive: #{name}"
              end

              resolved.pop
            else
              resolved << segment
            end
          end
          raise PathEscapeError, "empty entry path: #{name}" if resolved.empty?

          resolved.join("/")
        end

        private

        def each_entry(bytes, label)
          require "stringio"
          require "zip"
          Zip::File.open_buffer(StringIO.new(bytes)) do |zip|
            zip.entries.each do |entry|
              next if entry.directory?

              name = read_entry_name(entry.name, label)
              yield name, entry.get_input_stream.read
            end
          end
        rescue Zip::Error, ArgumentError, IOError, TypeError => e
          raise InvalidArchiveError,
                "#{label}: invalid ZIP archive: #{e.message}"
        end

        def read_entry_name(name, label)
          resolve(name)
        rescue PathEscapeError => e
          raise InvalidArchiveError, "#{label}: #{e.message}"
        end

        def raise_missing_root!(label, entries)
          listed = entries.keys.sort.join(", ")
          detail = listed.empty? ? "" : " (entries: #{listed})"
          raise MissingRootError,
                "#{label}: missing #{ROOT_NAME} at archive root#{detail}"
        end

        # The exchange structure is UTF-8 text (clause 5.2).
        def decode_root(content)
          content.dup.force_encoding(Encoding::UTF_8)
        end
      end

      def initialize(root:, entries: {})
        @root = root.to_s.dup.freeze
        @entries = {}
        entries.each do |name, content|
          key = self.class.resolve(name)
          if key == ROOT_NAME
            raise ArchiveError,
                  "entry name #{ROOT_NAME} is reserved for the root " \
                  "exchange structure"
          end
          @entries[key] = content.to_s
        end
      end

      # The parsed root exchange structure.
      def population
        @population ||= Parser.parse(root)
      end

      # Resolve an entry path relative to `relative_to` (default: the
      # root exchange structure at the archive root).
      def resolve(name, relative_to: ROOT_NAME)
        self.class.resolve(name, relative_to: relative_to)
      end

      # The bytes of a named entry: the root exchange structure for
      # `ISO-10303.p21`, otherwise a subsidiary entry.
      def entry(name, relative_to: ROOT_NAME)
        key = resolve(name, relative_to: relative_to)
        return root if key == ROOT_NAME

        @entries.fetch(key) do
          raise MissingEntryError,
                "entry #{key} not found in archive " \
                "(entries: #{@entries.keys.sort.join(', ')})"
        end
      end

      def entry?(name, relative_to: ROOT_NAME)
        key = resolve(name, relative_to: relative_to)
        key == ROOT_NAME || @entries.key?(key)
      end

      # Serialize the archive deterministically: the root entry first,
      # then subsidiary entries in name order, each stamped with
      # ENTRY_TIME.
      def to_zip
        require "stringio"
        require "zip"
        files = { ROOT_NAME => root }
        @entries.sort_by { |name, _| name }.each do |name, content|
          files[name] = content
        end
        io = StringIO.new
        Zip::OutputStream.write_buffer(io) do |zos|
          files.each do |name, content|
            zos.put_next_entry(
              Zip::Entry.new("", name, time: ENTRY_TIME),
            )
            zos.write(content)
          end
        end
        io.string
      end

      # Write the archive to a file path.
      def write(path)
        File.binwrite(path, to_zip)
        path
      end
    end
  end
end
