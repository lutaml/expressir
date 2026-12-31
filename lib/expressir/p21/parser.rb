# frozen_string_literal: true

module Expressir
  module P21
    # Facade: parse an ISO 10303-21 exchange structure into a
    # {Population} (TODO.eengine/06 step 1).
    #
    # The grammar ships as a compiled PARG artifact
    # (+iso-10303-21.artifact.json+, the checksummed single source of
    # truth shared with expressir-rs; issue #625). The artifact is the
    # only lane: the ruby DSL grammar retired once the artifact lane
    # had a release cycle behind it (2.4.66/2.4.67), and the baked
    # DSL trees (spec/fixtures/p21/conformance/*.tree.json) pin the
    # replay byte-for-byte.
    module Parser
      module_function

      # Parse exchange-structure text, or the bytes of a `.stpz` ZIP
      # archive (Annex A.4), whose root entry is `ISO-10303.p21`.
      def parse(source)
        source = Archive.from_bytes(source).root if Archive.zip?(source)
        Builder.build(artifact_tree(source))
      end

      # Parse a Part 21 file path: plain exchange-structure text or a
      # ZIP archive (`.stpz`), detected by content.
      def parse_file(path)
        parse(read_source(path))
      end

      # The exchange-structure text of a Part 21 file path: plain text
      # or the root entry of a `.stpz` ZIP archive.
      def read_source(path)
        bytes = File.binread(path)
        return Archive.from_bytes(bytes, label: path).root if Archive.zip?(bytes)

        if path.to_s.downcase.end_with?(".stpz")
          raise InvalidArchiveError, "#{path}: not a ZIP archive"
        end

        bytes.force_encoding(Encoding::UTF_8)
      end

      def artifact_tree(source)
        artifact.parse("exchange_structure", source)
      end

      ARTIFACT_SLOT = :__expressir_p21_parser_artifact__

      def artifact
        Expressir::Context.local(ARTIFACT_SLOT) do
          require "parsanol" unless defined?(Parsanol)
          Parsanol::PARG::Artifact.load(
            Expressir.root_path.join("lib/expressir/p21/iso-10303-21.artifact.json").to_s,
          )
        end
      end
    end
  end
end
