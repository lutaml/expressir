# frozen_string_literal: true

require "digest"
require "json"

module Expressir
  module Express
    # Ruby bridge to the expressir-core Rust crate (parse + model
    # extraction). Available when the native extension is built;
    # callers fall back to the pure-Ruby parser otherwise.
    #
    module Core
      # The embedded grammar source shipped beside the library; its
      # SHA-256 is the grammar identity the core compiled-set header
      # records (expressir-rs `grammar_digest`).
      GRAMMAR_ASSET = File.expand_path(
        "../../../grammar-parg/express-grammar.parg", __dir__
      )
      # EXPRESSIR_DISABLE_NATIVE=1 forces the pure-Ruby fallback lanes
      # even when the extension is present: the no-native lane is a
      # supported configuration (issue #623) — CI runs the suite on
      # both lanes so fallback drift cannot land.
      NATIVE_AVAILABLE = ENV["EXPRESSIR_DISABLE_NATIVE"] != "1" && begin
        require "expressir/expressir_core"
        true
      rescue LoadError
        begin
          # Platform gems carry the fat-binary layout
          # (lib/expressir/<major.minor>/expressir_core.so); rubygems
          # does not resolve versioned dirs under a nested require path,
          # so the version segment is explicit - same contract as
          # parsanol's loader.
          ruby_version = RUBY_VERSION.split(".").take(2).join(".")
          require "expressir/#{ruby_version}/expressir_core"
          true
        rescue LoadError
          begin
            require_relative "../../../ext/expressir_core/expressir_core"
            true
          rescue LoadError
            false
          end
        end
      end

      # The SHA-256 of the embedded EXPRESS grammar: the same identity
      # the Rust core compiles into its artifacts. Prefers a native
      # bind when the extension exposes one and hashes the shipped
      # grammar asset otherwise; nil when neither is available.
      def self.grammar_digest
        return ::Expressir::Core.grammar_digest if bind?(:grammar_digest)
        return nil unless File.file?(GRAMMAR_ASSET)

        Digest::SHA256.hexdigest(File.binread(GRAMMAR_ASSET))
      end

      # Whether the EXTENSION carries a bind. Every wrapper below is
      # always defined and raises NotImplementedError for an extension
      # older than its bind, so `respond_to?` on this module says
      # nothing about the extension: a lane must be chosen against the
      # bind itself (expressir#811 — the 2.5.5 lane-selection crash).
      def self.bind?(name)
        NATIVE_AVAILABLE && ::Expressir::Core.respond_to?(name)
      end

      # Whether the extension carries the incremental session API
      # (expressir-rs#254): the LSP document lane parses through it when
      # present and falls back to the full Ruby-lane parse otherwise.
      def self.incremental_session_available?
        NATIVE_AVAILABLE &&
          ::Expressir::Core.const_defined?(:IncrementalSession, false)
      end

      # Whether the extension carries the attached-model incremental
      # edit lane (expressir#1030): an `IncrementalSession` whose
      # current tree (`attached`) and edits (`apply_edit_attached`)
      # hydrate straight into Ruby model objects, with no wire JSON
      # string and no Ruby `from_hash` round trip. The LSP document
      # fast lane selects it when present.
      def self.incremental_attached_available?
        incremental_session_available? &&
          ::Expressir::Core::IncrementalSession.method_defined?(:attached) &&
          ::Expressir::Core::IncrementalSession.method_defined?(:apply_edit_attached) &&
          ::Expressir::Core::IncrementalSession.method_defined?(:has_tree?)
      rescue NameError
        false
      end

      # Parse EXPRESS source and return the model as a plain Hash in the
      # lutaml wire shape (to_hash-compatible), ready for
      # Expressir::Model::ExpFile.from_hash. `path` is the relative file
      # path used for file/base_path wiring in the model.
      def self.parse_to_model_hash(source, path)
        JSON.parse(::Expressir::Core.parse_to_model_hash(source, path))
      end

      # Parse EXPRESS source into the hydrated model with the remark
      # attachment run in the core (issue #20): the wire carries the
      # attached remarks before hydration, so the Ruby RemarkAttacher
      # never runs on this lane.
      def self.parse_to_model_attached(source, path, annotations: false)
        ::Expressir::Core.parse_to_model_attached(source, path, annotations)
      end

      # Like parse_to_model_attached, but also returns the attached
      # wire JSON string ([model, wire_json]) so the file retains a
      # lossless handle for the Rust formatter (issue #22).
      def self.parse_to_model_attached_with_wire(source, path, annotations: false)
        unless NATIVE_AVAILABLE &&
            ::Expressir::Core.respond_to?(:parse_to_model_attached_with_wire)
          raise NotImplementedError, "core wire retention unavailable"
        end

        model, wire_json =
          ::Expressir::Core.parse_to_model_attached_with_wire(source, path, annotations)
        model.wire_parents
        model.core_wire = wire_json
        model
      end

      # The from_file fast lane: the attached wire JSON only — the
      # remark attachment runs in the core over the wire and the
      # result serializes straight out, skipping the magnus object
      # construction (which measured ~90s on the 3MB corpus wire; the
      # Ruby tier hydrates via ExpFile.from_hash, linear on real
      # wires). The returned string becomes the model's `core_wire`
      # handle for the Rust formatter (issue #22).
      def self.parse_to_model_attached_hash(source, path, annotations: false)
        unless NATIVE_AVAILABLE &&
            ::Expressir::Core.respond_to?(:parse_to_model_attached_hash)
          raise NotImplementedError, "core attached-hash unavailable"
        end

        ::Expressir::Core.parse_to_model_attached_hash(source, path, annotations)
      end

      # The fast lane with references resolved (expressir#635): like
      # parse_to_model_attached_hash, but `base_path` is filled on every
      # reference by the core's resolver over the wire before
      # serialization — the Ruby ResolveReferencesModelVisitor never
      # runs, at any file size (the 256KB delegation cap priced the old
      # lane's Ruby to_hash round trip, not the resolver).
      def self.parse_to_model_resolved_hash(source, path, annotations: false)
        unless NATIVE_AVAILABLE &&
            ::Expressir::Core.respond_to?(:parse_to_model_resolved_hash)
          raise NotImplementedError, "core resolved-hash unavailable"
        end

        ::Expressir::Core.parse_to_model_resolved_hash(source, path, annotations)
      end

      # Scan remarks (issue #20): an Array of typed `Expressir::Core::RemarkUnit`
      # value objects mirroring RemarkScanner::Remark's fields (position,
      # end_position, line, text, tag, format), straight from the Rust scanner.
      def self.scan_remarks(source, annotations: false)
        raise NotImplementedError, "the native extension is unavailable" unless NATIVE_AVAILABLE

        ::Expressir::Core.scan_remarks(source, annotations)
      end

      # SourceFormatter (issue #22): the rendered EXPRESS text for one
      # file's model-hash wire, straight from the Rust formatter.
      def self.format_model_hash(wire, no_remarks: false, keep_untagged_remarks: false)
        raise NotImplementedError, "the native extension is unavailable" unless NATIVE_AVAILABLE

        ::Expressir::Core.format_model_hash(JSON.generate(wire), no_remarks, keep_untagged_remarks)
      end

      # Semantic checks (issue #21): the Checker's findings over one
      # file's model-hash wire, as an Array of typed
      # `Expressir::Core::CheckNote` value objects with
      # id/severity/schema/message in the checker's canonical order.
      # `dialect` is nil or a Dialect value; the 1994 edition is
      # translated to the short form the core expects.
      def self.check_model_hash(wire, dialect = nil)
        check_model_hash_json(JSON.generate(wire), dialect)
      end

      # Like check_model_hash, over an already-serialized wire JSON
      # string (issue #1063): the Checker's core path passes the
      # retained ExpFile#core_wire straight through, skipping the Ruby
      # to_hash walk and the JSON encode. `dialect` is nil or a Dialect
      # value; the 1994 edition is translated to the short form the
      # core expects.
      def self.check_model_hash_json(wire_json, dialect = nil)
        raise NotImplementedError, "the native extension is unavailable" unless NATIVE_AVAILABLE

        core_dialect = case dialect
                       when nil then nil
                       when Dialect::EDITION_1994, "10303-11:1994" then "1994"
                       else dialect.to_s
                       end
        ::Expressir::Core.check_model_hash(wire_json, core_dialect)
      end

      # The ASCII scan (#643): the violation rows for one file's source
      # — run, line, character column, char details with replacement
      # suggestions. Mirrors NonAsciiViolationCollection's scan exactly
      # (the differential gate proves it).
      def self.scan_ascii_source(source, check_remarks)
        unless NATIVE_AVAILABLE &&
            ::Expressir::Core.respond_to?(:scan_ascii)
          raise NotImplementedError, "the native scan is unavailable"
        end

        JSON.parse(::Expressir::Core.scan_ascii(JSON.generate(source), check_remarks))
      end

      # The documentation-coverage engine (#644): per-schema entity rows
      # in walk order over an attached model-hash wire — {type, name,
      # documented, skipped} per entity, the ruby engine's exact
      # classification (the coverage parity gate proves it).
      def self.coverage_model_hash(wire, skip_types)
        unless NATIVE_AVAILABLE &&
            ::Expressir::Core.respond_to?(:coverage_model_hash)
          raise NotImplementedError, "core coverage unavailable"
        end

        JSON.parse(
          ::Expressir::Core.coverage_model_hash(
            JSON.generate(wire), JSON.generate(skip_types)
          ),
        )
      end

      # The clause 9 uos binding writer (#640): the XML document for one
      # population + schema wire pair — byte-identical to the ruby
      # P28::Uos.emit (the uos parity gate proves it).
      def self.uos_xml(population_wire, schema_wire, options)
        unless NATIVE_AVAILABLE && ::Expressir::Core.respond_to?(:uos_xml)
          raise NotImplementedError, "the native uos writer is unavailable"
        end

        ::Expressir::Core.uos_xml(
          JSON.generate(population_wire),
          JSON.generate(schema_wire),
          JSON.generate(options),
        )
      end

      # The EXPRESS → XML Schema writer (#641): the xs:schema document
      # for one schema wire — byte-identical to the ruby
      # Expressir::Express::Xsd.format (the xsd parity gate proves it).
      def self.xsd_xml(schema_wire)
        unless NATIVE_AVAILABLE && ::Expressir::Core.respond_to?(:xsd_xml)
          raise NotImplementedError, "the native xsd writer is unavailable"
        end

        ::Expressir::Core.xsd_xml(JSON.generate(schema_wire))
      end

      # Reference resolution (expressir#635): the resolved model-hash
      # wire — base_path filled on every reference node exactly like the
      # Ruby ResolveReferencesModelVisitor. Returns the Hash for
      # ExpFile.from_hash rehydration.
      def self.resolve_model_hash(wire)
        unless NATIVE_AVAILABLE &&
            ::Expressir::Core.respond_to?(:resolve_model_hash)
          raise NotImplementedError, "core resolution unavailable"
        end

        JSON.parse(::Expressir::Core.resolve_model_hash(JSON.generate(wire)))
      end

      # The LSP document-symbol rows (#646): one native pass over a
      # document's text — {name, kind, span_line, span_end_line,
      # sel_start, sel_len} per row, the ruby walk's exact output
      # (the rs lsp_symbols gate differential-pins the engine).
      def self.lsp_symbols(source)
        unless NATIVE_AVAILABLE && ::Expressir::Core.respond_to?(:lsp_symbols)
          raise NotImplementedError, "the native symbols engine is unavailable"
        end

        JSON.parse(::Expressir::Core.lsp_symbols(source))
      end

      # Syntax gate through the native symbols engine: parses `source`
      # and returns the raw symbol-rows JSON without the Ruby decode
      # (callers that only need the parse discard it). Raises on a
      # parse error, NotImplementedError when the extension lacks the
      # symbols bind.
      def self.lsp_parse_source!(source)
        unless bind?(:lsp_symbols)
          raise NotImplementedError, "the native symbols engine is unavailable"
        end

        ::Expressir::Core.lsp_symbols(source)
      end

      # The LSP navigation inventory (#646 PR-2): declarations and
      # references over a resolved document — the rows the Workspace
      # consumes for definition/references/rename support.
      def self.lsp_inventory(source)
        unless NATIVE_AVAILABLE && ::Expressir::Core.respond_to?(:lsp_inventory)
          raise NotImplementedError, "the native inventory engine is unavailable"
        end

        JSON.parse(::Expressir::Core.lsp_inventory(source))
      end

      # The LSP rename edits (#646 PR-3): the required byte-exact edit
      # rows for a declaration rename — {start, end, newText} per
      # TextEdit over the document's references and declaration.
      def self.lsp_rename_edits(source, path)
        unless NATIVE_AVAILABLE && ::Expressir::Core.respond_to?(:lsp_rename_edits)
          raise NotImplementedError, "the native rename engine is unavailable"
        end

        JSON.parse(::Expressir::Core.lsp_rename_edits(source, path))
      end

      # Parse EXPRESS source into the hydrated model directly: the
      # extension walks the wire definition once and constructs every
      # node through Serializable.instantiate (lutaml's fast
      # bulk constructor). Falls back to the hash path when either
      # the extension or the lutaml instantiate API is absent.
      def self.parse_to_model(source, path)
        unless ::Expressir::Core.respond_to?(:parse_to_model) &&
            Model::ExpFile.respond_to?(:instantiate)
          raise NotImplementedError,
                "direct model construction unavailable; use parse_to_model_hash"
        end

        ::Expressir::Core.parse_to_model(source, path)
      end

      # Lazy handle over a compiled-set artifact (M2): `wire_paths`
      # lists the set's files without hydrating anything; `hydrate_one`
      # builds a single file's model on demand. Renderers that touch
      # one schema per page hydrate one schema per page instead of the
      # whole repository.
      def self.lazy_set(path)
        unless NATIVE_AVAILABLE
          raise NotImplementedError,
                "lazy set unavailable without the native extension"
        end
        unless ::Expressir::Core.const_defined?(:Set) &&
            ::Expressir::Core::Set.method_defined?(:hydrate_one)
          raise NotImplementedError, "lazy set unavailable; ext too old"
        end

        ::Expressir::Core::Set.open(path)
      end

      # Compile many files concurrently: jobs are [read_path,
      # wire_path] pairs; the block receives (wire_path, model, error)
      # per job in completion order. Workers run on native threads, so
      # they keep compiling while the block hydrates and post-processes
      # each model.
      def self.parse_batch(jobs, workers: 0)
        unless ::Expressir::Core.respond_to?(:const_defined?) &&
            ::Expressir::Core.const_defined?(:BatchStream)
          raise NotImplementedError,
                "batch compile unavailable; parse files individually"
        end

        stream = ::Expressir::Core::BatchStream.start(jobs, workers)
        while (item = stream.next)
          path, model, error = item
          yield(path, model, error)
        end
      end

      # The concatenated artifact over a resolved repository (#636):
      # the interface closure of `root` in `repository` plus the artifact
      # text (the sections embed the files the wire names). Returns
      # [schema_ids, artifact] from the Rust closure walk.
      def self.concat_schema(repository, root)
        unless NATIVE_AVAILABLE && ::Expressir::Core.respond_to?(:concat_schema)
          raise NotImplementedError, "core concat unavailable"
        end

        # The repository's wire nests schemas under files; the Rust
        # closure consumes the flat ExpFile shape ({"schemas": [...]}).
        wire = JSON.generate(
          "schemas" => Array(repository.schemas).map(&:to_hash),
        )
        root_id = root.respond_to?(:id) ? root.id : root.to_s
        ids, artifact = ::Expressir::Core.concat_schema(wire, root_id)
        [ids, artifact]
      end

      # The P21 recovery envelope over raw exchange-structure text
      # (#627): the population on well-formed input, the failure
      # forensics (failure wire, consumed extent, resync spans,
      # partial records) on malformed input. Returns the envelope as
      # a Hash; recovery is Rust-only — there is no Ruby fallback
      # parser to fall back to.
      def self.parse_population_recovering(source)
        unless NATIVE_AVAILABLE && ::Expressir::Core.respond_to?(:parse_population_recovering)
          raise NotImplementedError, "core p21 recovery unavailable"
        end

        JSON.parse(::Expressir::Core.parse_population_recovering(source))
      end

      # The eengine-style per-instance cross-reference report
      # (eengine `--xref` parity): the report text over an EXPRESS
      # schema and a Part 21 population. Rust-only — the report is
      # the native op's output verbatim.
      def self.xref(schema_source, population_source)
        unless NATIVE_AVAILABLE && ::Expressir::Core.respond_to?(:xref)
          raise NotImplementedError, "core xref unavailable"
        end

        ::Expressir::Core.xref(schema_source, population_source)
      end

      # The SHTOLO longform over a resolved repository (#636): the
      # full stage order runs in Rust over the repository's flat wire.
      # Returns the longform schema's wire JSON string.
      def self.flatten_schema(repository, root, longform_name)
        unless NATIVE_AVAILABLE && ::Expressir::Core.respond_to?(:flatten_schema)
          raise NotImplementedError, "core flatten unavailable"
        end

        root_id = root.respond_to?(:id) ? root.id : root.to_s
        wire = JSON.generate(
          "schemas" => Array(repository.schemas).map(&:to_hash),
        )
        ::Expressir::Core.flatten_schema(wire, root_id, longform_name)
      end
    end
  end
end
