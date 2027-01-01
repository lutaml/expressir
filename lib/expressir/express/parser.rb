# frozen_string_literal: true

require "digest"
require "json"
require "parsanol"

module Expressir
  module Express
    # Public-facing parser facade.
    #
    # Three concerns were split out (TODO.bugs/09):
    # - Grammar rules → {Grammar::Parser} (~250 Parsanol rules)
    # - Schema-block splitting → {SchemaBlockScanner}
    # - I/O orchestration → this class (from_file, from_exp, etc.)
    #
    # The facade delegates grammar work to Grammar::Parser and block
    # extraction to SchemaBlockScanner. All public methods remain
    # backward-compatible.
    class Parser
      # Threshold for using memory-bounded fresh parse (bytes)
      LARGE_FILE_THRESHOLD = 1024 * 1024 # 1 MB

      class << self
        # Delegate grammar-level queries to Grammar::Parser.
        def native_available? = Grammar::Parser.native_available?
        def cached_parser = Grammar::Parser.cached_parser
        def cached_grammar_json = Grammar::Parser.cached_grammar_json
        def cached_schema_grammar_json = Grammar::Parser.cached_schema_grammar_json
        def parse_native(source) = Grammar::Parser.parse_native(source)
        def clear_parser_cache = Grammar::Parser.clear_parser_cache
      end

      # UTF-8 BOM byte sequence (EF BB BF). Some editors prepend this
      # to EXPRESS files; the parser fails because SCHEMA isn't at byte 0.
      def self.strip_bom(source)
        bytes = source.b
        return source unless bytes.bytesize >= 3 &&
          bytes.getbyte(0) == 0xEF &&
          bytes.getbyte(1) == 0xBB &&
          bytes.getbyte(2) == 0xBF

        bytes.byteslice(3..).force_encoding(source.encoding)
      end
      private_class_method :strip_bom

      # The batch path only: the file's raw bytes, BOM-stripped. The
      # batch workers open the files themselves, so their source offsets
      # are raw-byte positions (CRLF intact) — a text-mode read would
      # translate CRLF on Windows and leave the attach pass's text
      # shorter than every offset past the first line end (#778). The
      # string-parsed paths keep text-mode reads: their offsets follow
      # the string that is handed over.
      def self.read_source_raw(file)
        strip_bom(File.binread(file).force_encoding(Encoding::UTF_8))
      end
      private_class_method :read_source_raw

      # Parses Express file into an Express model.
      # @param file [String] Express file path
      # @param skip_references [Boolean] skip resolving references
      # @param include_source [Boolean] attach original source code to model elements
      # @param use_native [Boolean] use native parser (default: true when available)
      # @param use_core [Boolean] use the Rust core parse path
      #   (default: true when the expressir-core extension is available;
      #   produces a byte-identical model to the Ruby path — see
      #   parser_core_parity_spec)
      # @return [Model::ExpFile] ExpFile containing parsed schemas
      # @raise [Error::SchemaParseFailure] if the schema file fails to parse
      # @param annotations [Boolean] recognize EXPRESSdoc annotations
      #   (`--- note`, `(** note *)`) in addition to remarks; they come
      #   back with the annotation remark formats (core lane).
      def self.from_file(file, skip_references: nil, include_source: nil,
                         root_path: nil, use_native: nil,
                         use_core: nil, dialect: nil,
                         annotations: false) # rubocop:disable Metrics/AbcSize
        Dialect.normalize(dialect)
        # use_native: false pins the Ruby grammar path; the core path
        # must not silently take over that request.
        use_core = Core::NATIVE_AVAILABLE if use_core.nil? && use_native != false
        if use_core && Core::NATIVE_AVAILABLE
          return from_file_core(file, skip_references: skip_references,
                                      include_source: include_source,
                                      root_path: root_path,
                                      annotations: annotations)
        end

        Expressir::Benchmark.measure_file(file) do
          source = strip_bom(File.read(file))

          schema_file = root_path ? Pathname.new(file.to_s).relative_path_from(root_path).to_s : file.to_s

          use_native = Grammar::Parser.native_available? if use_native.nil?

          begin
            ast = if use_native && Grammar::Parser.native_available?
                    begin
                      Grammar::Parser.parse_native(source)
                    rescue StandardError
                      Grammar::Parser.parse_ruby(source)
                    end
                  else
                    Grammar::Parser.parse_ruby(source)
                  end
          rescue Parsanol::ParseFailed => e
            raise Error::SchemaParseFailure.new(schema_file, e)
          end

          exp_file = ::Expressir::Express::Builder.build_with_remarks(ast, source: source,
                                                                           include_source: include_source,
                                                                           annotations: annotations)

          # issue #537 part 2: a remark-only fragment (no SCHEMA
          # wrapper — e.g. conversion artifacts) parses to an empty
          # model; report it as the missing schema it is rather than a
          # grammar dump.
          if Array(exp_file&.schemas).empty?
            raise Expressir::SchemaNotFoundError,
                  "no schema found in #{schema_file} (remark-only or empty input)"
          end

          transfer_header_to_schema(exp_file, source)

          exp_file.path = schema_file
          exp_file.schemas.each do |schema|
            schema.file = schema_file
            schema.file_basename = File.basename(schema_file, ".exp")
          end

          unless skip_references
            Expressir::Benchmark.measure_references do
              exp_file = resolve_references!(exp_file, source_size: source&.bytesize)
            end
          end

          exp_file
        end
      end

      # Parses Express files into an Express model.
      # @param files [Array<String>] Express file paths
      # @param skip_references [Boolean] skip resolving references
      # @param include_source [Boolean] attach original source code to model elements
      # @param use_native [Boolean] use native parser (default: true when available)
      # @yield [filename, schemas, error] Optional block called for each file
      # @return [Model::Repository] Repository containing all parsed ExpFiles
      def self.from_files(files, skip_references: nil, include_source: nil,
                          root_path: nil, use_native: nil, max_processes: nil,
                          compiled_set: nil, dialect: nil, &progress)
        Dialect.normalize(dialect)
        set_path = compiled_set || ENV.fetch("EXPRESSIR_COMPILED_SET", nil)
        if set_path && core_set_available?
          repo = from_compiled_set(set_path, files,
                                   skip_references: skip_references,
                                   include_source: include_source,
                                   root_path: root_path)
          return repo if repo
        end

        # EXPRESSIR_BATCH=0 escapes the native batch workers: their
        # Rust threads crash the process under some loads (SIGILL in
        # the mpmc recv park — see GH batch-crash report); sequential
        # parsing is slower but proven stable.
        batch_disabled = ENV["EXPRESSIR_BATCH"] == "0"
        all_exp_files = if batch_available? && !batch_disabled && files.size > 1
                          from_files_batch(
                            files, include_source: include_source,
                                   root_path: root_path,
                                   max_processes: max_processes,
                                   compiled_set_out: set_path
                          ) do |file, exp_file, error|
                            progress&.call(file, exp_file&.schemas, error)
                          end
                        elsif ParallelFiles.sequential?(files, max_processes)
                          parse_files_sequentially(
                            files, skip_references: skip_references, include_source: include_source,
                                   root_path: root_path, use_native: use_native
                          ) do |file, exp_file, error|
                            progress&.call(file, exp_file&.schemas, error)
                          end
                        else
                          ParallelFiles.run(
                            files,
                            max_processes: max_processes,
                            parse: lambda do |file|
                              from_file(file, skip_references: true, root_path: root_path,
                                              use_native: use_native)
                            end,
                          ) do |file, exp_file, error|
                            progress&.call(file, exp_file&.schemas, error)
                          end
                        end

        repository = build_repository(all_exp_files, skip_references: skip_references)
        if set_path && !skip_references && !File.exist?(set_path) &&
            !all_exp_files.include?(nil)
          if core_set_available?
            write_compiled_set(set_path, files, all_exp_files, root_path)
          else
            warn "expressir: compiled-set write to #{set_path} skipped: " \
                 "the expressir-core native extension is unavailable"
          end
        end
        if set_path && !skip_references && File.exist?(set_path)
          files = all_exp_files.compact
          RefsOverlay.write(set_path, files)
          graph = Model::Indexes::ItemGraph.new(repository)
          repository.item_graph = graph
          require "json"
          File.write("#{set_path}.graph.json", JSON.generate(graph.tables))
        end

        repository
      end

      # Core path: the Rust extension parses and emits the model hash
      # directly (lutaml wire shape); Ruby hydrates, then remark
      # attachment runs on the source as usual.
      def self.from_file_core(file, skip_references: nil,
                              include_source: nil, root_path: nil,
                              annotations: false, &block)
        unless Core::NATIVE_AVAILABLE
          raise Error::StreamingUnsupportedError,
                "core parse requires the native extension"
        end

        Expressir::Benchmark.measure_file(file) do
          source = strip_bom(File.read(file))
          schema_file = root_path ? Pathname.new(file.to_s).relative_path_from(root_path).to_s : file.to_s

          remarks_attached = false
          references_resolved = false
          fast_lane = false
          retained_wire_json = nil
          exp_file =
            begin
              if Core.bind?(:parse_to_model_attached_hash)
                # The fast lane: the core attaches the remarks over the
                # wire and serializes it; the Ruby tier hydrates via
                # from_hash (linear on real corpus wires) — the magnus
                # object construction (~90s on the 3MB corpus wire)
                # never runs.
                remarks_attached = true
                fast_lane = true
                # References resolve in the core over that same wire
                # before serialization (expressir#635), so the Ruby
                # visitor and its to_hash delegation never run here.
                references_resolved = !skip_references &&
                  Core.bind?(:parse_to_model_resolved_hash)
                wire_json =
                  if references_resolved
                    Core.parse_to_model_resolved_hash(source, schema_file,
                                                      annotations: annotations)
                  else
                    Core.parse_to_model_attached_hash(source, schema_file,
                                                      annotations: annotations)
                  end
                wire = JSON.parse(wire_json)
                retained_wire_json = wire_json
                Model::ExpFile.from_hash(wire)&.tap(&:wire_parents)
              elsif Core.bind?(:parse_to_model_attached_with_wire)
                remarks_attached = true
                Core.parse_to_model_attached_with_wire(source, schema_file,
                                                       annotations: annotations)
                  .tap(&:wire_parents)
              else
                Core.parse_to_model(source, schema_file).tap(&:wire_parents)
              end
            rescue NotImplementedError
              begin
                # The wrapper already parses: the wire arrives as a Hash.
                wire = Core.parse_to_model_hash(source, schema_file)
                strip_end_offsets!(wire)
                Model::ExpFile.from_hash(wire)&.tap(&:wire_parents)
              rescue StandardError => e
                raise Error::SchemaParseFailure.new(schema_file, e)
              end
            rescue StandardError => e
              raise Error::SchemaParseFailure.new(schema_file, e)
            end

          # The fast lane's wire carries the #712 slice extension from
          # the core (extend_source_slices_in_wire); the Ruby re-pass
          # would be redundant work on corpus-scale files.
          slice_extension_in_core = fast_lane
          finalize_loaded_file(exp_file, source, schema_file,
                               include_source: include_source,
                               remarks_attached: remarks_attached,
                               annotations: annotations,
                               slice_extension_in_core: slice_extension_in_core)

          unless skip_references || references_resolved
            Expressir::Benchmark.measure_references do
              exp_file = resolve_references!(exp_file, source_size: source&.bytesize)
            end
          end

          # Attach the retained wire after every parse post-pass
          # (finalization, Ruby reference resolution): those writes are
          # part of hydration, not model edits. A later model write
          # clears it (ModelElement#invalidate_retained_wire!), so a
          # wire is only ever kept for a model that still matches it.
          if retained_wire_json && exp_file.is_a?(Model::ExpFile)
            exp_file.core_wire = retained_wire_json
            exp_file.core_wire_stamp = exp_file.structural_stamp
          end

          exp_file
        end
      end
      private_class_method :from_file_core

      # The #635 delegation contract: when the native extension is
      # available AND the source is small, resolution runs in Rust over
      # the model wire (the lutaml mapping is the only
      # serialization path) and the resolved wire re-hydrates through
      # from_hash (which preserves empty collections since #573).
      # Large sources keep the Ruby visitor: the wire round trip is
      # asymptotically worse than the visitor there — the delegation
      # measured 2.7x on the small-file suite, held at geometry scale
      # (100KB), and collapsed at schema encyclopaedia scale (the
      # 622KB fixture's ~30MB wire made one parse take minutes: the
      # 49-minute CI wall vs main's 2m44s). 256KB sits between the
      # proven scales.
      RESOLVE_DELEGATION_THRESHOLD = 256 * 1024

      # Lanes are chosen against the EXTENSION's bind (Core.bind?), never
      # against the Core wrappers, which are always defined and raise for
      # an older extension (expressir#811).
      def self.resolve_references!(exp_file, source_size: nil)
        if source_size && source_size <= RESOLVE_DELEGATION_THRESHOLD &&
            Core.bind?(:resolve_model_hash)
          begin
            merge_base_paths!(exp_file, Core.resolve_model_hash(exp_file.to_hash))
            return exp_file
          rescue NotImplementedError
            # A version-skewed local ext carries the parse binds but
            # not this one; the Ruby visitor keeps the lane alive.
          end
        end
        ResolveReferencesModelVisitor.new.visit(exp_file)
        exp_file
      end

      # The delegation is LOSSLESS because only base_path moves: a
      # from_hash rehydration cannot preserve the model — lutaml's
      # to_hash drops empty collections, so a paren-less call (nil
      # parameters, #556) would rehydrate as an empty list and the
      # distinction would be destroyed. The resolved wire and the model
      # walk in lockstep (to_hash serializes this exact node tree in
      # attribute order) and each SimpleReference's base_path copies
      # onto its model node.
      def self.merge_base_paths!(node, wire)
        return unless node.is_a?(Model::ModelElement) && wire.is_a?(Hash)

        if node.is_a?(Model::References::SimpleReference) && wire.key?("base_path")
          node.base_path = wire["base_path"]
        end
        wire.each do |key, wval|
          next if wval.nil? || key == "_class" || key == "parent" || key == "base_path"

          attr = key.to_sym
          next unless node.respond_to?(attr)

          nval = node.public_send(attr)
          case nval
          when Array
            wval.each_with_index { |w, i| merge_base_paths!(nval[i], w) } if wval.is_a?(Array)
          when Model::ModelElement
            merge_base_paths!(nval, wval) if wval.is_a?(Hash)
          end
        end
      end
      private_class_method :resolve_references!, :merge_base_paths!

      # Shared post-parse steps for every core-path file: remark
      # attachment, header-remark transfer, and path wiring.
      def self.finalize_loaded_file(exp_file, source, schema_file,
                                    include_source: nil, remarks_attached: false,
                                    annotations: false, slice_extension_in_core: false)
        if source && include_source != false && !remarks_attached
          RemarkAttacher.new(source, annotations: annotations).attach(exp_file)
        elsif source && include_source != false && remarks_attached &&
            !slice_extension_in_core
          # The core/batch lanes attach in Rust; their slices still need
          # the remark-aware extension (#712) unless the core already
          # applied it over the wire (the from_file fast lane).
          RemarkAttacher.extend_source_slices(exp_file, source)
        end

        transfer_header_to_schema(exp_file, source)

        exp_file.path = schema_file
        exp_file.schemas.each do |schema|
          schema.file = schema_file
          schema.file_basename = File.basename(schema_file, ".exp")
        end
      end

      # The model layer declares no source_end_offset; the wire carries
      # it for the attacher, and the from_hash fallback must not see it.
      def self.strip_end_offsets!(obj)
        case obj
        when Hash
          obj.delete("source_end_offset")
          obj.each_value { |value| strip_end_offsets!(value) }
        when Array
          obj.each { |value| strip_end_offsets!(value) }
        end
        obj
      end
      private_class_method :strip_end_offsets!

      private_class_method :finalize_loaded_file

      # Whether the native batch compiler is usable: the extension is
      # loaded and exposes BatchStream.
      def self.batch_available?
        Core::NATIVE_AVAILABLE &&
          ::Expressir::Core.const_defined?(:BatchStream, false)
      end
      private_class_method :batch_available?

      # Whether the compiled-set artifact APIs are exposed.
      def self.core_set_available?
        Core::NATIVE_AVAILABLE && ::Expressir::Core.const_defined?(:Set, false)
      end

      # Concurrent core-path parse: workers compile in the background
      # while this thread hydrates, attaches remarks, and reports
      # progress per file. Results keep the input order; a file that
      # fails to parse is nil-padded exactly like the other paths.
      def self.from_files_batch(files, include_source: nil, root_path: nil,
                                max_processes: nil, compiled_set_out: nil,
                                &progress)
        schema_file_for = lambda do |file|
          root_path ? Pathname.new(file.to_s).relative_path_from(root_path).to_s : file.to_s
        end
        wire_paths = files.map { |f| schema_file_for.call(f) }
        physical = wire_paths.zip(files.map(&:to_s)).to_h

        results = {}
        jobs = files.map { |f| [f.to_s, schema_file_for.call(f)] }
        # Outcomes arrive in completion order; files are finalized and
        # reported in input order (the contract every other path keeps).
        pending = {}
        stream = ::Expressir::Core::BatchStream.start(jobs, max_processes.to_i)
        cursor = 0
        while (item = stream.next)
          wire_path, model, error = item
          if error
            # Unreadable sources raise like every other path; parse
            # failures nil-pad and report.
            raise Errno::ENOENT, error if error.start_with?("read ")

            pending[wire_path] = [nil, error]
          else
            pending[wire_path] = [model, nil]
          end
          while (entry = pending[wire_paths[cursor]])
            pending.delete(wire_paths[cursor])
            ordered_path = wire_paths[cursor]
            file = physical[ordered_path]
            loaded, load_error = entry
            if loaded
              source = read_source_raw(file)
              loaded.wire_parents
              finalize_loaded_file(loaded, source, ordered_path,
                                   include_source: include_source)
              results[ordered_path] = loaded
              yield(file, loaded, nil)
            else
              results[ordered_path] = nil
              yield(file, nil,
                    Error::SchemaParseFailure.new(ordered_path,
                                                  RuntimeError.new(load_error)))
            end
            cursor += 1
          end
        end

        if compiled_set_out && !results.value?(nil)
          stream.write_set(compiled_set_out, physical,
                           Expressir::Version::VERSION)
          RemarkOverlay.write(compiled_set_out, results.values.compact)
        end

        wire_paths.map { |wire_path| results[wire_path] }
      end
      private_class_method :from_files_batch

      # Warm start from a compiled-set artifact. Returns nil (caller
      # falls back to compiling) when the artifact is unreadable or no
      # longer matches the sources. Remarks are re-attached from the
      # source files and references are resolved as usual — everything
      # not carried by the wire is deterministic and cheap to rebuild.
      def self.from_compiled_set(path, files, skip_references: nil,
                                 include_source: nil, root_path: nil, &progress)
        schema_file_for = lambda do |file|
          root_path ? Pathname.new(file.to_s).relative_path_from(root_path).to_s : file.to_s
        end
        physical = files.to_h { |f| [schema_file_for.call(f), f.to_s] }

        set = begin
          ::Expressir::Core::Set.open(path)
        rescue StandardError
          nil
        end
        return nil if set.nil?
        return nil unless set.matches_sources(physical) == true

        models = []
        while (pair = set.next)
          wire_path, model = pair
          file = physical[wire_path]
          # The artifact wire is pre-remark; the overlay carries them
          # (plus header remarks and remark-derived structures), so the
          # RemarkAttacher never runs on a warm load.
          finalize_loaded_file(model, nil, wire_path,
                               include_source: include_source)
          models << model
          progress&.call(file || wire_path, model.schemas, nil)
        end

        # One walk wires parent pointers and applies both sidecars (the
        # remark overlay and the resolved-reference overlay) — the
        # parent wiring and each overlay used to walk the whole tree
        # separately (#985).
        remark_overlay = RemarkOverlay.load(path)
        refs_overlay = RefsOverlay.load(path)
        ModelTraversal.each_model(models, wire_parents: true) do |node, key|
          if remark_overlay && (entry = remark_overlay[key])
            RemarkOverlay.apply_entry(node, entry)
          end
          if refs_overlay && node.is_a?(Model::References::SimpleReference)
            RefsOverlay.apply_base_path(node, refs_overlay[key])
          end
        end

        repository = build_repository(models, skip_references: true)
        graph_path = "#{path}.graph.json"
        if File.exist?(graph_path)
          require "json"
          repository.item_graph =
            Model::Indexes::ItemGraph.from_tables(JSON.parse(File.read(graph_path)))
        end
        if skip_references || refs_overlay
          # Either explicitly skipping resolution or the compiled-set
          # refs sidecar already re-bound the references.
        else
          Expressir::Benchmark.measure_references do
            ResolveReferencesModelVisitor.new.visit(repository)
          end
        end
        repository
      end
      private_class_method :from_compiled_set

      def self.parse_files_sequentially(files, skip_references: nil,
include_source: nil, root_path: nil, use_native: nil, &block)
        all_exp_files = []

        files.each do |file|
          exp_file = from_file(file, skip_references: true,
                                     root_path: root_path, use_native: use_native)
          all_exp_files << exp_file

          yield(file, exp_file, nil) if block
        rescue StandardError => e
          # Nil-pad so results align with files by index, exactly like the
          # parallel path does.
          all_exp_files << nil if e.is_a?(Error::SchemaParseFailure)
          yield(file, nil, e) if block
          raise unless e.is_a?(Error::SchemaParseFailure)
        end

        all_exp_files
      end

      # Artifact write for the non-batch paths (single file,
      # EXPRESSIR_BATCH=0, small sequential sets): serializes the
      # parsed models through Core.write_set, producing the same
      # artifact shape the batch path writes natively. The wire is
      # pre-remark — RemarkOverlay.write carries the remark-derived
      # attributes, exactly as it does for the batch path.
      def self.write_compiled_set(set_path, files, exp_files, root_path)
        require "digest"
        require "json"
        schema_file_for = lambda do |file|
          root_path ? Pathname.new(file.to_s).relative_path_from(root_path).to_s : file.to_s
        end
        entries = files.zip(exp_files).map do |file, exp_file|
          [schema_file_for.call(file),
           Digest::SHA256.file(file.to_s).hexdigest,
           JSON.generate(strip_remark_wire(exp_file.to_hash))]
        end
        ::Expressir::Core.write_set(set_path, entries, Expressir::Version::VERSION)
        RemarkOverlay.write(set_path, exp_files)
      end
      private_class_method :write_compiled_set

      # Deep copy of a serialized model without the RemarkOverlay
      # attributes: the artifact wire carries only the parsed model;
      # untagged remarks are plain hashes that the Rust hydrator
      # cannot instantiate, and every remark-derived value belongs to
      # the overlay anyway.
      def self.strip_remark_wire(node)
        case node
        when Hash
          node.each_with_object({}) do |(key, value), out|
            out[key] = strip_remark_wire(value) unless RemarkOverlay::CAPTURED.include?(key)
          end
        when Array
          node.map { |value| strip_remark_wire(value) }
        else
          node
        end
      end
      private_class_method :strip_remark_wire

      def self.build_repository(all_exp_files, skip_references: nil)
        # The retained per-file wires survive the reference-resolution
        # visit: the visit fills base_path on the model references while
        # the core checker consumes the wire and resolves references over
        # it itself, so the wire stays valid for the check (and for the
        # Rust formatter) exactly as it did on the parse lane.
        retained = all_exp_files.map do |file|
          next unless file.is_a?(Model::ExpFile)

          [file.core_wire, file.core_wire_stamp]
        end
        repository = Model::Repository.new(files: all_exp_files)

        unless skip_references
          Expressir::Benchmark.measure_references do
            ResolveReferencesModelVisitor.new.visit(repository)
          end
        end
        all_exp_files.each_with_index do |file, index|
          wire, stamp = retained[index]
          next unless wire && file.is_a?(Model::ExpFile) && file.core_wire.nil?

          file.core_wire = wire
          file.core_wire_stamp = stamp
        end

        repository
      end

      # Parses Express content string into an Express model.
      # @param content [String] EXPRESS source code
      # @param skip_references [Boolean] skip resolving references
      # @param include_source [Boolean] attach original source code to model elements
      # @param use_native [Boolean] use native parser (default: true when available)
      # @param use_streaming [Boolean] parse through the Parsanol builder
      #   callbacks (StreamingBuilder reconstructs the capture-tree AST the
      #   native parse returns, without the intermediate Rust-side
      #   tree). Requires the native extension: raises
      #   {Error::StreamingUnsupportedError} when it is absent.
      # @param annotations [Boolean] recognize EXPRESSdoc annotations
      #   (`--- note`, `(** note *)`) in addition to remarks — the same
      #   flag from_file takes.
      # @return [Model::ExpFile] Parsed ExpFile
      # @raise [Error::SchemaParseFailure] if the content fails to parse
      def self.from_exp(content, skip_references: nil, include_source: nil,
                         use_native: nil, use_streaming: false, dialect: nil,
                         annotations: false)
        Dialect.normalize(dialect)
        content = strip_bom(content)
        if use_streaming && !Grammar::Parser.native_extension_available?
          raise Error::StreamingUnsupportedError,
                "streaming parse requires the parsanol native extension"
        end

        # The native direct-model lane (issue #1060): the Rust core parses
        # and hydrates the model straight into Ruby objects, and the Ruby
        # RemarkAttacher runs over it so remarks attach with the Ruby
        # Builder lane's exact semantics (the core's own attach pass
        # diverges on single-line compound trailing remarks, e.g.
        # `CASE ... END_CASE; -- why`). `use_native: false` pins the Ruby
        # Builder lane, and Core.bind? falls away when the extension is
        # absent or EXPRESSIR_DISABLE_NATIVE=1.
        if !use_streaming && use_native != false &&
            Core.bind?(:parse_to_model) &&
            Model::ExpFile.respond_to?(:instantiate)
          return from_exp_native(content,
                                 skip_references: skip_references,
                                 annotations: annotations)
        end

        use_native = Grammar::Parser.native_available? if use_native.nil?

        exp_file =
          if use_streaming
            begin
              Grammar::Parser.parse_streaming(content,
                                              include_source: include_source,
                                              annotations: annotations)
            rescue Parsanol::ParseFailed, StandardError => e
              raise Error::SchemaParseFailure.new("(from string)", e)
            end
          else
            begin
              ast = if use_native && Grammar::Parser.native_available?
                      Grammar::Parser.parse_native(content)
                    else
                      Grammar::Parser.parse_ruby(content)
                    end
            rescue Parsanol::ParseFailed, StandardError => e
              raise Error::SchemaParseFailure.new("(from string)", e)
            end

            ::Expressir::Express::Builder.build_with_remarks(ast,
                                                             source: content,
                                                             include_source: include_source,
                                                             annotations: annotations)
          end

        # issue #537 part 2: same gate as from_file — a remark-only
        # fragment is a missing schema, not a grammar dump
        if Array(exp_file&.schemas).empty?
          raise Expressir::SchemaNotFoundError,
                "no schema found in (from string) (remark-only or empty input)"
        end

        transfer_header_to_schema(exp_file, content)

        exp_file.schemas.each do |schema|
          schema.file = nil
          schema.file_basename = nil
        end

        unless skip_references
          Expressir::Benchmark.measure_references do
            ResolveReferencesModelVisitor.new.visit(exp_file)
          end
        end

        exp_file
      end

      # The native direct-model lane for source strings (issue #1060): the
      # Rust core parses and hydrates the model straight into Ruby objects
      # (Core.parse_to_model), then the Ruby post-parse passes run in the
      # Ruby Builder lane's order: parent pointers, remark attachment
      # (RemarkAttacher — exact remark semantics, including the source-slice
      # extension #712), the pre-SCHEMA header remark transfer, and
      # reference resolution (unless skip_references).
      #
      # from_exp models are pathless (the Ruby Builder lane leaves the
      # file path and schema file fields nil): clear the parse path the
      # wire carries before node paths feed the remark attach and the
      # resolver, and clear the schema file fields afterwards.
      def self.from_exp_native(content, skip_references: nil, annotations: false)
        exp_file =
          begin
            Core.parse_to_model(content, "(from string)")
          rescue StandardError => e
            raise Error::SchemaParseFailure.new("(from string)", e)
          end

        # issue #537 part 2: same gate as the Ruby lane — a remark-only
        # fragment is a missing schema, not an empty model
        if Array(exp_file&.schemas).empty?
          raise Expressir::SchemaNotFoundError,
                "no schema found in (from string) (remark-only or empty input)"
        end

        exp_file.path = nil
        exp_file.wire_parents
        # Remark attachment stays Ruby's: the core's own attach pass
        # diverges on trailing remarks of single-line compound statements
        # (`IF ...; END_IF; -- why` lands on the inner statement). A source
        # with no comment opener carries neither remarks nor annotations,
        # so the attach pass (its two position-index builds included) is
        # skipped outright.
        if content.include?("--") || content.include?("(*")
          RemarkAttacher.new(content, annotations: annotations).attach(exp_file)
        end
        finalize_wire_model(exp_file, content)
        exp_file.schemas.each do |schema|
          schema.file = nil
          schema.file_basename = nil
        end
        unless skip_references
          Expressir::Benchmark.measure_references do
            ResolveReferencesModelVisitor.new.visit(exp_file)
          end
        end
        exp_file
      end
      private_class_method :from_exp_native

      # The Ruby-side post-parse pass a wire-hydrated model still needs
      # (the core wire carries remarks attached and references resolved —
      # the same passes the core lanes run): the pre-SCHEMA remark header
      # transfer from_exp performs. Used by the LSP incremental session
      # (expressir-rs#254).
      def self.finalize_wire_model(exp_file, source)
        transfer_header_to_schema(exp_file, source)
        exp_file
      end

      # Transfer file-level untagged remarks that appear before the first
      # SCHEMA keyword to the first schema's +header+ attribute so they are
      # accessible via +schema.header+ and through Liquid drops.
      def self.transfer_header_to_schema(exp_file, source = nil)
        return unless exp_file.untagged_remarks&.any?
        return unless exp_file.schemas&.any?
        return unless source

        schema_pos = source.b.index(/\bSCHEMA\b/)
        return unless schema_pos

        header_remarks = exp_file.untagged_remarks.select do |r|
          r.source_offset && r.source_offset < schema_pos
        end
        return unless header_remarks.any?

        header_text = header_remarks.map(&:text).join("\n")
        exp_file.schemas.first.header = header_text
        exp_file.untagged_remarks -= header_remarks
      end
      private_class_method :transfer_header_to_schema
      private_class_method :parse_files_sequentially
      private_class_method :build_repository
    end
  end
end
