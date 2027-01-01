# frozen_string_literal: true

require "json"
require "yaml"

module Expressir
  module Express
    # Schema slice extraction (expressir#1101).
    #
    # Computes the minimal declaration closure for a set of root
    # declarations (entities, types, functions, rules, procedures,
    # constants or subtype constraints, or a selection spec) in a schema.
    # The closure follows local declaration references and the schema's
    # USE FROM / REFERENCE FROM interfaces: every needed declaration is
    # taken from the schema that declares it, and interface clauses are
    # narrowed to the imported items the slice actually uses.
    #
    # The output is short-form EXPRESS -- one schema per schema that
    # contributes declarations, each keeping its interface clauses (with
    # local aliases preserved). An interface item reached through a
    # transitive USE re-export is rewritten as a direct interface to the
    # declaring schema under the local name through which the source
    # schema sees it, so the slice checks cleanly without the intermediate
    # schema. Remarks, headers and source declaration order travel with
    # the declarations.
    class Slicer
      # Base error for slice failures.
      class Error < Expressir::Error; end

      # Malformed or missing input (file, selection spec, schema).
      class InputError < Error; end

      # A root declaration does not resolve in the root schema.
      class UnresolvedRootError < Error
        attr_reader :roots

        def initialize(message, roots: [])
          @roots = roots
          super(message)
        end
      end

      # A root declaration is qualified with (or only declared in) another
      # schema than the selected root schema.
      class CrossSchemaRootError < UnresolvedRootError; end

      # A root name matches more than one declaration in the root schema.
      class AmbiguousRootError < UnresolvedRootError; end

      # Strict mode: included declarations contain unresolved references.
      class UnresolvedReferenceError < Error
        attr_reader :unresolved

        def initialize(message, unresolved: [])
          @unresolved = unresolved
          super(message)
        end
      end

      # Declaration kind (manifest name) => Schema collection attribute.
      KIND_COLLECTIONS = {
        "constant" => :constants,
        "type" => :types,
        "entity" => :entities,
        "subtype_constraint" => :subtype_constraints,
        "function" => :functions,
        "rule" => :rules,
        "procedure" => :procedures,
      }.freeze

      COLLECTION_KINDS = KIND_COLLECTIONS.invert.freeze

      # Selection-spec keys (singular and plural, case-insensitive) =>
      # canonical declaration kind.
      KIND_ALIASES = {
        "constant" => "constant", "constants" => "constant",
        "type" => "type", "types" => "type",
        "entity" => "entity", "entities" => "entity",
        "subtype_constraint" => "subtype_constraint",
        "subtype_constraints" => "subtype_constraint",
        "function" => "function", "functions" => "function",
        "rule" => "rule", "rules" => "rule",
        "procedure" => "procedure", "procedures" => "procedure"
      }.freeze

      # Collections that name a declaration usable from expressions/types
      # (the TypeResolver lookup order).
      REFERENCEABLE_COLLECTIONS = %i[
        types entities functions procedures constants
      ].freeze

      # Emitted declaration order for models with no declaration_order.
      GROUPED_COLLECTION_ORDER = %i[
        types entities subtype_constraints functions rules procedures
      ].freeze

      USE_KIND = "USE"
      REFERENCE_KIND = "REFERENCE"

      # Runtime schema lookup for one slice resolution.
      Binding = Struct.new(:declaration, :defining_schema, :local_name,
                           :hops, keyword_init: true)
      Hop = Struct.new(:schema, :interface, :foreign_schema, :item, :kind,
                       :local_name, keyword_init: true)
      RootSpec = Struct.new(:kind, :schema_name, :name, keyword_init: true)
      RootEntry = Struct.new(:schema, :declaration, :kind, :id,
                             keyword_init: true)
      Requirement = Struct.new(:kind, :target_schema, :orig_id, :local_name,
                               :declaration, :interface, :item, :via,
                               keyword_init: true)
      InterfacePlan = Struct.new(:kind, :target_id, :original, :items,
                                 :item_keys, keyword_init: true)
      ItemPlan = Struct.new(:orig_id, :alias_id, :original_item,
                            :local_name, :defined_in, :via, :source_index,
                            keyword_init: true)

      # The result of a slice: sliced schema models, the dependency
      # manifest, and renderers for EXPRESS / JSON / DIM metadata.
      class Result
        attr_reader :root_schema, :schemas, :manifest

        def initialize(root_schema:, schemas:, manifest:)
          @root_schema = root_schema
          @schemas = schemas
          @manifest = manifest
        end

        # The slice as short-form EXPRESS: one SCHEMA block per sliced
        # schema, root first, dependency schemas ordered by name. A
        # schema's pre-SCHEMA header remark is emitted above its SCHEMA
        # head (the formatter prints declarations, not the file header).
        def express_text(include_header: true)
          key = include_header ? :with_header : :without_header
          @texts ||= {}
          @texts[key] ||= "#{schemas.map do |schema|
            format_schema(schema, include_header: include_header)
          end.join("\n\n")}\n"
        end
        alias to_express express_text
        alias text express_text

        # Per-schema EXPRESS text keyed by schema id, in emitted order.
        def schema_texts(include_header: true)
          schemas.to_h do |schema|
            [schema.id, "#{format_schema(schema, include_header: include_header)}\n"]
          end
        end

        # The dependency manifest as JSON.
        def manifest_json(pretty: true)
          pretty ? JSON.pretty_generate(manifest) : JSON.generate(manifest)
        end

        # The slice as an Express-G Annex D DIM 0.2 schema-level document:
        # one node per sliced schema and one edge per narrowed interface
        # (with the preserved local aliases as labels).
        def dim
          @dim ||= Expressir::Interop::Expressg.schema_level(schemas)
        end

        def dim_json(pretty: true)
          pretty ? JSON.pretty_generate(dim) : JSON.generate(dim)
        end

        # The JSON-serializable slice document shared by the MCP tool and
        # `expressir slice --format json`.
        def to_h(metadata: nil)
          document = {
            "root" => root_schema.id,
            "roots" => manifest["roots"],
            "schemas" => schemas.map(&:id),
            "text" => express_text,
            "manifest" => manifest,
            "engine" => "ruby",
          }
          document["dim"] = dim if metadata.to_s == "dim"
          document
        end

        private

        def format_schema(schema, include_header:)
          body = Expressir::Express::Formatter.format(schema)
          header = schema.header.to_s
          return body if !include_header || header.empty?

          block = header.include?("\n") ? "(*\n#{header}\n*)" : "(* #{header} *)"
          "#{block}\n#{body}"
        end
      end

      class << self
        # Convenience: construct and slice in one call.
        def slice(root_schema, repository, roots:, strict: false)
          new(root_schema, repository, roots: roots, strict: strict).slice
        end

        # Loads a root EXPRESS file and its interface closure from disk
        # and slices the selected schema. Returns a {Result}.
        def slice_file(path, roots:, manifest: nil, stepmod: nil,
                       schema: nil, strict: false)
          root, repository, missing = load_input(
            path, manifest: manifest, stepmod: stepmod, schema: schema
          )
          new(root, repository, roots: roots, strict: strict,
                                missing_schemas: missing).slice
        end

        # Loads a root EXPRESS file plus every schema reachable through
        # its USE FROM / REFERENCE FROM interfaces. Returns
        # [root_schema, repository, missing_schema_names].
        #
        # Resolution order matches the parity commands: an explicit ELF
        # schema manifest (manifest:) wins, then a STEPmod checkout
        # (stepmod:), then the file's own directory and enclosing
        # schemas/ tree. Interface targets declared in any already-loaded
        # file need no separate file (multi-schema files are supported);
        # targets that cannot be located are returned in the missing list
        # rather than failing the load, so a slice that does not need
        # them still succeeds (strict/resolution reports them if used).
        def load_input(path, manifest: nil, stepmod: nil, schema: nil)
          root_path = File.expand_path(path.to_s)
          raise InputError, "path not found: #{root_path}" unless File.file?(root_path)

          index = load_schema_index(root_path, manifest: manifest,
                                               stepmod: stepmod)
          files, missing = closure_files(root_path, index)
          repository = parse_files(files)
          root = select_loaded_root(repository, root_path, schema)
          [root, repository, missing]
        rescue Thor::Error => e
          raise InputError, e.message
        end

        # Parses a selection spec file (YAML or JSON): a list of root
        # names, or a map with kind keys / roots / schema.
        def selection_from_file(path)
          raise InputError, "selection file not found: #{path}" unless File.file?(path)

          data = YAML.safe_load_file(path, permitted_classes: [Symbol],
                                           aliases: true)
          unless data.is_a?(Hash) || data.is_a?(Array)
            raise InputError,
                  "selection file #{path} must contain a list or mapping"
          end

          data
        rescue Psych::Exception => e
          raise InputError, "could not parse selection file #{path}: #{e.message}"
        end

        # Normalizes roots (string, array of strings, kind map, or
        # selection spec hash) into RootSpec values.
        def normalize_roots(roots, root_schema: nil)
          specs = []
          collect_root_specs(roots, specs, root_schema: root_schema)
          if specs.empty?
            raise Error, "at least one root declaration is required"
          end

          specs
        end

        private

        def load_schema_index(root_path, manifest:, stepmod:)
          Expressir::Commands::ParityInputs.schema_index(
            root_path, manifest: manifest, stepmod: stepmod
          )
        end

        # Width-first closure of files for the root file: a schema name
        # already declared by a loaded file needs no lookup; other
        # interface names resolve through +index+ and are queued.
        def closure_files(root_path, index)
          queue = [root_path]
          seen = {}
          declared = {}
          missing = {}
          until queue.empty?
            file = queue.shift
            next if seen[file]

            seen[file] = true
            source = read_source(file)
            source.scan(/\bSCHEMA\s+(\w+)/i).flatten.each do |name|
              declared[name.safe_downcase] = true
            end
            Expressir::Commands::ParityInputs.closure_names(source).each do |dep|
              key = dep.safe_downcase
              next if declared.key?(key)

              dep_path = index&.[](key)
              if dep_path && File.file?(dep_path)
                queue << File.expand_path(dep_path)
              else
                missing[key] ||= dep
              end
            end
          end
          absent = missing.reject { |key, _| declared.key?(key) }
          [seen.keys, absent.values.sort_by(&:safe_downcase)]
        end

        def read_source(file)
          File.read(file)
        rescue SystemCallError => e
          raise InputError, "could not read #{file}: #{e.message}"
        end

        def parse_files(files)
          repository = Expressir::Express::Parser.from_files(
            files, skip_references: true, max_processes: 1
          )
          failed = Array(repository.files).each_with_index.filter_map do |file, index|
            files[index] if file.nil?
          end
          if failed.any?
            raise InputError,
                  "#{failed.length} schema file(s) failed to parse: " \
                  "#{failed.join(', ')}"
          end

          repository
        rescue Expressir::Express::Error::ExpressError => e
          raise InputError, e.message
        end

        def select_loaded_root(repository, root_path, schema)
          schemas = Array(repository.schemas).compact
          if schema && !schema.to_s.empty?
            found = schemas.find { |s| s.id.to_s.casecmp?(schema.to_s) }
            unless found
              available = schemas.map(&:id).join(", ")
              raise InputError,
                    "no schema '#{schema}' in #{root_path} (available: #{available})"
            end
            return found
          end

          declared = read_source(root_path).scan(/\bSCHEMA\s+(\w+)/i)
            .flatten.first
          schemas.find { |s| s.id.to_s.casecmp?(declared.to_s) } ||
            schemas.first ||
            raise(InputError, "no schema found in #{root_path}")
        end

        # ---- selection spec normalization ----

        def collect_root_specs(value, specs, root_schema:)
          case value
          when String, Symbol
            specs << parse_root_string(value.to_s)
          when Array
            value.each do |entry|
              collect_root_specs(entry, specs, root_schema: root_schema)
            end
          when Hash
            collect_root_specs_hash(value, specs, root_schema: root_schema)
          when nil
            nil
          else
            raise Error,
                  "roots must be strings, arrays or kind/name maps " \
                  "(got #{value.class})"
          end
        end

        def collect_root_specs_hash(hash, specs, root_schema:)
          hash.each do |raw_key, raw_value|
            key = raw_key.to_s
            lower = key.safe_downcase
            case lower
            when "roots"
              collect_root_specs(raw_value, specs, root_schema: root_schema)
            when "schema"
              validate_selection_schema(raw_value, root_schema)
            when "kind", "names"
              # handled as a pair below
            else
              kind = KIND_ALIASES[lower]
              unless kind
                raise Error,
                      "unknown selection key '#{key}' " \
                      "(expected kinds: #{KIND_ALIASES.keys.uniq.join(', ')}, " \
                      "roots, schema, kind, names)"
              end
              add_kind_names(kind, raw_value, specs)
            end
          end
          collect_kind_names_pair(hash, specs)
        end

        def collect_kind_names_pair(hash, specs)
          kind_value = hash_key(hash, "kind")
          names_value = hash_key(hash, "names")
          return if kind_value.nil? && names_value.nil?

          unless kind_value && names_value
            raise Error, "selection map needs both 'kind' and 'names'"
          end

          kind = KIND_ALIASES[kind_value.to_s.safe_downcase]
          raise Error, "unknown root kind '#{kind_value}'" unless kind

          add_kind_names(kind, names_value, specs)
        end

        def hash_key(hash, wanted)
          pair = hash.find { |k, _| k.to_s.safe_downcase == wanted }
          pair && pair[1]
        end

        def add_kind_names(kind, value, specs)
          entries = value.is_a?(Array) ? value : [value]
          entries.each do |entry|
            unless entry.is_a?(String) || entry.is_a?(Symbol)
              raise Error, "root names must be strings (got #{entry.class})"
            end

            spec = parse_root_string(entry.to_s)
            if spec.kind && spec.kind != kind
              raise Error,
                    "root '#{entry}' declares kind '#{spec.kind}' inside a " \
                    "'#{kind}' selection"
            end
            spec.kind = kind
            specs << spec
          end
        end

        def parse_root_string(text)
          value = text.to_s.strip
          raise Error, "empty root name" if value.empty?

          kind = nil
          if (match = /\A([A-Za-z_]+)\s*:\s*(.+)\z/.match(value))
            kind = KIND_ALIASES[match[1].safe_downcase]
            unless kind
              raise Error,
                    "unknown root kind '#{match[1]}' " \
                    "(expected: #{KIND_COLLECTIONS.keys.join(', ')})"
            end
            value = match[2].strip
            raise Error, "empty root name" if value.empty?
          end

          schema_name = nil
          parts = value.split(".", -1)
          if parts.length > 1
            unless parts.length == 2 && !parts[0].empty? && !parts[1].empty?
              raise Error,
                    "qualified root '#{text}' must be 'Schema.declaration'"
            end
            schema_name = parts[0]
            value = parts[1]
          end

          RootSpec.new(kind: kind, schema_name: schema_name, name: value)
        end

        def validate_selection_schema(value, root_schema)
          return if value.nil? || value.to_s.empty?
          return unless root_schema

          unless value.to_s.casecmp?(root_schema.id.to_s)
            raise CrossSchemaRootError.new(
              "selection selects schema '#{value}' but the root schema is " \
              "'#{root_schema.id}'; select that schema as the root instead",
              roots: [value],
            )
          end
        end
      end

      attr_reader :root_schema, :repository

      # root_schema: the schema the roots are resolved in.
      # repository:  any object exposing +schemas+ (ExpFile / Repository)
      #              holding the interface closure.
      # roots:       declaration names, kind map or selection spec (see
      #              {.normalize_roots}).
      # strict:      raise {UnresolvedReferenceError} when included
      #              declarations contain unresolved references.
      # missing_schemas: interface target names the loader could not find
      #              (reported in the manifest).
      def initialize(root_schema, repository, roots:, strict: false,
                     missing_schemas: [])
        raise Error, "root schema is required" unless root_schema
        raise Error, "repository is required" unless repository

        @root_schema = root_schema
        @repository = repository
        @strict = strict
        @missing_schemas = Array(missing_schemas)
        @all_schemas = Array(repository.schemas).compact
        @by_name = {}
        @all_schemas.each do |schema|
          id = schema.id
          @by_name[id.safe_downcase] ||= schema if id
        end
        if @root_schema.id
          @by_name[@root_schema.id.safe_downcase] = @root_schema
        end
        @root_entries = resolve_roots(
          self.class.normalize_roots(roots, root_schema: @root_schema),
        )
        @requirements = {}.compare_by_identity
        @included = {}.compare_by_identity
        @edges = {}.compare_by_identity
        @unresolved = []
        @unresolved_seen = {}
      end

      # Computes the slice and returns a {Result}.
      def slice
        process_closure
        @unresolved.sort_by! do |entry|
          [entry["schema"].to_s.safe_downcase,
           entry["declaration"].to_s.safe_downcase,
           entry["reference"].to_s.safe_downcase,
           entry["context"].to_s]
        end
        check_strict!

        ordered = ordered_schemas
        built = ordered.map { |schema| build_slice_schema(schema) }
        wire_and_resolve!(built)
        manifest = build_manifest(built)
        Result.new(
          root_schema: built.first.model,
          schemas: built.map(&:model),
          manifest: manifest,
        )
      end

      private

      # ---- root resolution ----

      def resolve_roots(specs)
        entries = specs.map { |spec| resolve_root(spec) }
        entries.uniq { |entry| [entry.kind, entry.id.to_s.safe_downcase] }
          .sort_by do |entry|
            [entry.kind, entry.id.to_s.safe_downcase, entry.id.to_s]
          end
      end

      def resolve_root(spec)
        if spec.schema_name &&
            !spec.schema_name.casecmp?(@root_schema.id.to_s)
          raise cross_schema_qualified_error(spec)
        end

        matches = root_matches(@root_schema, spec.name, spec.kind)
        if matches.length > 1
          raise AmbiguousRootError.new(
            "ambiguous root '#{spec.name}' in schema '#{@root_schema.id}' " \
            "(matches #{matches.map { |d, k| "#{k} #{d.id}" }.join(', ')})",
            roots: [spec],
          )
        end
        if matches.length == 1
          declaration, kind = matches.first
          return RootEntry.new(schema: @root_schema, declaration: declaration,
                               kind: kind, id: declaration.id)
        end

        raise unresolved_root_error(spec)
      end

      def cross_schema_qualified_error(spec)
        target = @by_name[spec.schema_name.safe_downcase]
        if target
          CrossSchemaRootError.new(
            "cross-schema root '#{spec.schema_name}.#{spec.name}' cannot " \
            "be sliced from root schema '#{@root_schema.id}'; slice schema " \
            "'#{target.id}' instead (e.g. --schema #{target.id})",
            roots: [spec],
          )
        else
          UnresolvedRootError.new(
            "root '#{spec.schema_name}.#{spec.name}' names unknown schema " \
            "'#{spec.schema_name}' (root schema is '#{@root_schema.id}')",
            roots: [spec],
          )
        end
      end

      def unresolved_root_error(spec)
        other_kind = if spec.kind
                       root_matches(@root_schema, spec.name, nil)
                         .find { |_, kind| kind != spec.kind }
                     end
        other_schema = other_schema_with(spec.name, spec.kind)
        if other_kind
          return UnresolvedRootError.new(
            "root '#{spec.name}' is not a #{spec.kind} in schema " \
            "'#{@root_schema.id}' (found as #{other_kind.last})",
            roots: [spec],
          )
        end
        if other_schema
          return CrossSchemaRootError.new(
            "root '#{spec.name}' is not declared in root schema " \
            "'#{@root_schema.id}'; it is declared in schema " \
            "'#{other_schema.id}' (slice schema '#{other_schema.id}' " \
            "instead, e.g. --schema #{other_schema.id})",
            roots: [spec],
          )
        end

        kind_label = spec.kind ? "#{spec.kind} " : ""
        names = available_root_names(@root_schema, spec.kind)
        shown = names.first(20)
        suffix = names.length > shown.length ? ", ... (#{names.length} total)" : ""
        available = if names.empty?
                      "no #{kind_label}declarations in the schema"
                    else
                      "available: #{shown.join(', ')}#{suffix}"
                    end
        UnresolvedRootError.new(
          "unresolved root '#{spec.name}': no #{kind_label}declaration " \
          "with that name in schema '#{@root_schema.id}' (#{available})",
          roots: [spec],
        )
      end

      def root_matches(schema, name, kind)
        return [] unless schema && name

        key = name.to_s.safe_downcase
        collections = if kind
                        [KIND_COLLECTIONS.fetch(kind)]
                      else
                        KIND_COLLECTIONS.values
                      end
        collections.flat_map do |collection|
          Array(schema.public_send(collection)).filter_map do |decl|
            next unless decl.id.to_s.safe_downcase == key

            [decl, COLLECTION_KINDS.fetch(collection)]
          end
        end
      end

      def other_schema_with(name, kind)
        key = name.to_s.safe_downcase
        @by_name.each_value do |schema|
          next if schema.equal?(@root_schema) || same_schema_id?(schema, @root_schema)

          return schema unless root_matches(schema, key, kind).empty?
        end
        nil
      end

      def available_root_names(schema, kind)
        collections = if kind
                        [KIND_COLLECTIONS.fetch(kind)]
                      else
                        KIND_COLLECTIONS.values
                      end
        collections.flat_map do |collection|
          Array(schema.public_send(collection)).filter_map(&:id)
        end.uniq.sort_by { |id| id.to_s.safe_downcase }
      end

      # ---- schema visibility / name resolution ----

      def schema_for_name(name)
        return nil if name.nil? || name.to_s.empty?

        @by_name[name.to_s.safe_downcase]
      end

      def interface_schema_name(iface)
        iface.schema.is_a?(String) ? iface.schema : iface.schema&.id
      end

      def item_ref_id(item)
        ref = item.ref
        ref.is_a?(String) ? ref : ref&.id
      end

      def item_local_name(item)
        item.id || item_ref_id(item)
      end

      def schema_local_index(schema)
        (@local_indexes ||= {}.compare_by_identity)[schema] ||= begin
          index = {}
          REFERENCEABLE_COLLECTIONS.each do |collection|
            Array(schema.public_send(collection)).each do |decl|
              id = decl.id
              next unless id

              index[id.safe_downcase] ||= decl
            end
          end
          index
        end
      end

      def resolve_name(schema, name, used_only: false)
        key = name.to_s.safe_downcase
        return nil if key.empty?

        cached = (@resolution_cache ||= {}.compare_by_identity)[schema] ||= {}
        cache_key = [key, used_only]
        return cached[cache_key] if cached.key?(cache_key)

        cached[cache_key] = lookup_name(schema, key, {}, used_only: used_only)
      end

      # Resolves +key+ in +schema+: local declarations first, then the
      # schema's interface clauses in source order. With used_only, only
      # USE interfaces chain (ISO 10303-11 11.3); the local lookup still
      # sees every referenceable declaration kind.
      def lookup_name(schema, key, seen, used_only: false)
        return nil unless schema

        trace = (seen[schema] ||= [])
        return nil if trace.include?(key)

        trace.push(key)
        begin
          declaration = schema_local_index(schema)[key]
          if declaration
            return Binding.new(declaration: declaration,
                               defining_schema: schema,
                               local_name: declaration.id,
                               hops: [].freeze)
          end

          Array(schema.interfaces).each do |iface|
            next if used_only && iface.kind != USE_KIND

            binding = lookup_via_interface(schema, iface, key, seen)
            return binding if binding
          end
          nil
        ensure
          trace.pop
        end
      end

      def lookup_via_interface(schema, iface, key, seen)
        foreign = schema_for_name(interface_schema_name(iface))
        return nil unless foreign

        items = Array(iface.items)
        binding = if items.empty?
                    lookup_omitted_interface(schema, iface, foreign, key, seen)
                  else
                    lookup_explicit_interface(schema, iface, foreign, items,
                                              key, seen)
                  end
        return nil unless binding

        binding.hops.length > 1 ? prefer_direct_binding(schema, key, binding) : binding
      end

      def lookup_omitted_interface(schema, iface, foreign, key, seen)
        inner = lookup_name(foreign, key, seen, used_only: true)
        return nil unless inner
        return nil unless usable_kind?(iface.kind, inner.declaration)

        hop = Hop.new(schema: schema, interface: iface,
                      foreign_schema: foreign, item: nil, kind: iface.kind,
                      local_name: inner.local_name)
        build_binding(inner, inner.local_name, hop)
      end

      def lookup_explicit_interface(schema, iface, foreign, items, key, seen)
        item = items.find do |candidate|
          item_local_name(candidate)&.safe_downcase == key
        end
        return nil unless item

        orig = item_ref_id(item)
        return nil if orig.nil?

        inner = lookup_name(foreign, orig.to_s.safe_downcase, seen,
                            used_only: true)
        return nil unless inner
        return nil unless usable_kind?(iface.kind, inner.declaration)

        local = item_local_name(item)
        hop = Hop.new(schema: schema, interface: iface,
                      foreign_schema: foreign, item: item, kind: iface.kind,
                      local_name: local)
        build_binding(inner, local, hop)
      end

      def build_binding(inner, local_name, hop)
        Binding.new(declaration: inner.declaration,
                    defining_schema: inner.defining_schema,
                    local_name: local_name,
                    hops: [hop, *inner.hops].freeze)
      end

      # When a name is visible both through a transitive USE re-export and
      # through a direct interface clause to the declaring schema, keep
      # the direct clause: it preserves the original interface kind, item
      # and alias instead of synthesising a new interface.
      def prefer_direct_binding(schema, key, transitive)
        declarer = transitive.defining_schema
        Array(schema.interfaces).each do |iface|
          foreign = schema_for_name(interface_schema_name(iface))
          next unless foreign
          next unless same_schema?(foreign, declarer)

          direct = direct_binding(schema, iface, foreign, key,
                                  transitive.declaration)
          return direct if direct
        end
        transitive
      end

      def direct_binding(schema, iface, foreign, key, declaration)
        items = Array(iface.items)
        if items.empty?
          inner = lookup_name(foreign, key, {}, used_only: true)
          return nil unless inner
          return nil unless inner.hops.empty?
          return nil unless inner.declaration.equal?(declaration)
          return nil unless usable_kind?(iface.kind, inner.declaration)

          hop = Hop.new(schema: schema, interface: iface,
                        foreign_schema: foreign, item: nil,
                        kind: iface.kind, local_name: inner.local_name)
          return Binding.new(declaration: inner.declaration,
                             defining_schema: foreign,
                             local_name: inner.local_name,
                             hops: [hop].freeze)
        end

        item = items.find do |candidate|
          item_local_name(candidate)&.safe_downcase == key
        end
        return nil unless item

        orig = item_ref_id(item)
        target = schema_local_index(foreign)[orig.to_s.safe_downcase]
        return nil unless target.equal?(declaration)
        return nil unless usable_kind?(iface.kind, target)

        local = item_local_name(item)
        hop = Hop.new(schema: schema, interface: iface,
                      foreign_schema: foreign, item: item, kind: iface.kind,
                      local_name: local)
        Binding.new(declaration: target, defining_schema: foreign,
                    local_name: local, hops: [hop].freeze)
      end

      def usable_kind?(interface_kind, declaration)
        allowed = if interface_kind == REFERENCE_KIND
                    Model::Declarations::Schema::REFERENCE_ITEM_KINDS
                  else
                    Model::Declarations::Schema::USE_ITEM_KINDS
                  end
        allowed.any? { |klass| declaration.is_a?(klass) }
      end

      def same_schema?(first, second)
        first.equal?(second) ||
          (first&.id && second&.id &&
            first.id.safe_downcase == second.id.safe_downcase)
      end

      def same_schema_id?(first, second)
        first&.id && second&.id &&
          first.id.safe_downcase == second.id.safe_downcase
      end

      # ---- closure ----

      def process_closure
        @queue = []
        @root_entries.each do |entry|
          add_dependency(entry.schema, entry.declaration)
        end
        until @queue.empty?
          schema, declaration = @queue.shift
          dependency_walk(schema, declaration)
        end
      end

      def add_dependency(schema, declaration)
        set = (@included[schema] ||= {}.compare_by_identity)
        return if set.key?(declaration)

        set[declaration] = true
        @queue << [schema, declaration]
      end

      def dependency_walk(schema, declaration)
        @walker_schema = schema
        @walker_declaration = declaration
        @walker_local_names = collect_local_names(declaration)
        @walker_visited = {}.compare_by_identity
        walk_declaration_body(declaration, schema, {})
      ensure
        @walker_local_names = nil
        @walker_visited = nil
      end

      # ---- dependency recording ----

      def record_binding(schema, binding)
        declaration = binding.declaration
        target_schema = binding.defining_schema
        return unless declaration

        source = @walker_declaration
        if same_schema?(target_schema, schema)
          return if declaration.equal?(source)

          add_edge(schema, source, {
            "schema" => schema.id,
            "kind" => declaration_kind(declaration),
            "id" => declaration.id,
          }.compact)
          add_dependency(schema, declaration)
        else
          edge = {
            "schema" => target_schema.id,
            "kind" => declaration_kind(declaration),
            "id" => declaration.id,
            "import_kind" => binding.hops.first&.kind,
            "alias" => alias_for_manifest(binding),
            "via" => binding.hops.map { |hop| hop_manifest(hop) },
          }.compact
          add_edge(schema, source, edge)
          add_requirement(schema, binding, target_schema)
          add_dependency(target_schema, declaration)
        end
      end

      def hop_manifest(hop)
        {
          "schema" => hop.schema.id,
          "kind" => hop.kind,
          "target" => hop.foreign_schema.id,
          "item" => hop.item ? item_ref_id(hop.item) : nil,
          "local_name" => hop.local_name,
        }.compact
      end

      def alias_for_manifest(binding)
        local = binding.local_name
        decl_id = binding.declaration.id
        return nil if local.nil? || decl_id.nil? || local.casecmp?(decl_id)

        local
      end

      def add_edge(schema, declaration, edge)
        by_decl = (@edges[schema] ||= {}.compare_by_identity)
        (by_decl[declaration] ||= []) << edge
      end

      def add_requirement(schema, binding, target_schema)
        first = binding.hops.first
        return unless first

        direct = binding.hops.length == 1
        requirement = Requirement.new(
          kind: first.kind,
          target_schema: target_schema,
          orig_id: binding.declaration.id,
          local_name: binding.local_name || binding.declaration.id,
          declaration: binding.declaration,
          interface: direct ? first.interface : nil,
          item: direct ? first.item : nil,
          via: binding.hops,
        )
        key = [requirement.kind, target_schema.id.to_s.safe_downcase,
               requirement.orig_id.to_s.safe_downcase,
               requirement.local_name.to_s.safe_downcase]
        reqs = (@requirements[schema] ||= {})
        existing = reqs[key]
        if existing.nil? ||
            requirement_rank(requirement) > requirement_rank(existing)
          reqs[key] = requirement
        end
      end

      def requirement_rank(requirement)
        return 2 if requirement.item
        return 1 if requirement.interface

        0
      end

      def record_unresolved(schema, declaration, name, context)
        key = [schema.id.to_s.safe_downcase, declaration.object_id,
               name.to_s.safe_downcase, context]
        return if @unresolved_seen.key?(key)

        @unresolved_seen[key] = true
        @unresolved << {
          "schema" => schema.id,
          "declaration" => declaration.id,
          "declaration_kind" => declaration_kind(declaration),
          "reference" => name,
          "context" => context,
        }
      end

      def declaration_kind(declaration)
        case declaration
        when Model::Declarations::Constant then "constant"
        when Model::Declarations::Type then "type"
        when Model::Declarations::Entity then "entity"
        when Model::Declarations::SubtypeConstraint then "subtype_constraint"
        when Model::Declarations::Function then "function"
        when Model::Declarations::Rule then "rule"
        when Model::Declarations::Procedure then "procedure"
        else
          declaration.class.name.to_s.split("::").last.to_s
            .gsub(/([a-z])([A-Z])/, '\1_\2').downcase
        end
      end

      # ---- walker ----

      def first_visit?(node)
        return true unless node.is_a?(Model::ModelElement)
        return false if @walker_visited.key?(node)

        @walker_visited[node] = true
        true
      end

      def walk_declaration_body(node, schema, bindings)
        case node
        when Model::Declarations::Entity
          walk_entity(node, schema, bindings)
        when Model::Declarations::Type
          walk_type_declaration(node, schema, bindings)
        when Model::Declarations::Function, Model::Declarations::Procedure
          walk_callable(node, schema, bindings)
        when Model::Declarations::Rule
          walk_rule(node, schema, bindings)
        when Model::Declarations::Constant
          walk_constant(node, schema, bindings)
        when Model::Declarations::SubtypeConstraint
          walk_subtype_constraint(node, schema, bindings)
        end
      end

      def walk_entity(entity, schema, bindings)
        return unless first_visit?(entity)

        local = bindings.dup
        collect_entity_bindings(entity, schema, local,
                                {}.compare_by_identity)
        Array(entity.subtype_of).each do |ref|
          walk_entity_ref_node(ref, schema, local)
        end
        walk_supertype_expression(entity.supertype_expression, schema, local)
        entity_attributes(entity).each do |attribute|
          walk_attribute(attribute, schema, local)
        end
        Array(entity.unique_rules).each do |rule|
          walk_unique_rule(rule, schema, local)
        end
        Array(entity.where_rules).each do |rule|
          walk_expression(rule.expression, schema, local) if rule.expression
        end
        Array(entity.informal_propositions).each do |prop|
          walk_expression(prop.expression, schema, local) if prop.expression
        end
      end

      def walk_type_declaration(type, schema, bindings)
        return unless first_visit?(type)

        local = bindings.dup
        Array(type.enumeration_items).each do |item|
          local[item.id.safe_downcase] = true if item.id
        end
        walk_type(type.underlying_type, schema, local) if type.underlying_type
        Array(type.where_rules).each do |rule|
          walk_expression(rule.expression, schema, local) if rule.expression
        end
        Array(type.informal_propositions).each do |prop|
          walk_expression(prop.expression, schema, local) if prop.expression
        end
      end

      def walk_callable(node, schema, bindings)
        return unless first_visit?(node)

        local = bindings.dup
        Array(node.parameters).each do |param|
          local[param.id.safe_downcase] = true if param.id
          walk_type(param.type, schema, bindings) if param.type
        end
        Array(node.variables).each do |variable|
          local[variable.id.safe_downcase] = true if variable.id
          walk_type(variable.type, schema, bindings) if variable.type
          walk_expression(variable.expression, schema, bindings) if variable.expression
        end
        if node.is_a?(Model::Declarations::Function) && node.return_type
          walk_type(node.return_type, schema, bindings)
        end
        walk_nested_declarations(node, schema, local)
        Array(node.statements).each do |statement|
          walk_expression(statement, schema, local)
        end
      end

      def walk_rule(node, schema, bindings)
        return unless first_visit?(node)

        local = bindings.dup
        Array(node.variables).each do |variable|
          local[variable.id.safe_downcase] = true if variable.id
          walk_type(variable.type, schema, bindings) if variable.type
          walk_expression(variable.expression, schema, bindings) if variable.expression
        end
        Array(node.applies_to).each do |ref|
          walk_entity_ref_node(ref, schema, local)
        end
        walk_nested_declarations(node, schema, local)
        Array(node.where_rules).each do |rule|
          walk_expression(rule.expression, schema, local) if rule.expression
        end
        Array(node.informal_propositions).each do |prop|
          walk_expression(prop.expression, schema, local) if prop.expression
        end
        Array(node.statements).each do |statement|
          walk_expression(statement, schema, local)
        end
      end

      def walk_nested_declarations(node, schema, bindings)
        Array(node.types).each { |child| walk_declaration_body(child, schema, bindings) }
        Array(node.entities).each { |child| walk_declaration_body(child, schema, bindings) }
        Array(node.subtype_constraints).each do |child|
          walk_declaration_body(child, schema, bindings)
        end
        Array(node.constants).each { |child| walk_declaration_body(child, schema, bindings) }
        Array(node.functions).each { |child| walk_callable(child, schema, bindings) }
        Array(node.procedures).each { |child| walk_callable(child, schema, bindings) }
      end

      def walk_constant(node, schema, bindings)
        return unless first_visit?(node)

        walk_type(node.type, schema, bindings) if node.type
        walk_expression(node.expression, schema, bindings) if node.expression
      end

      def walk_subtype_constraint(node, schema, bindings)
        return unless first_visit?(node)

        walk_entity_ref_node(node.applies_to, schema, bindings) if node.applies_to
        Array(node.total_over).each do |ref|
          walk_entity_ref_node(ref, schema, bindings)
        end
        walk_supertype_expression(node.supertype_expression, schema, bindings)
      end

      def walk_attribute(attribute, schema, bindings)
        return unless first_visit?(attribute)

        if attribute.supertype_attribute
          walk_supertype_attribute(attribute.supertype_attribute, schema,
                                   bindings)
        end
        walk_type(attribute.type, schema, bindings) if attribute.type
        return if attribute.is_a?(Model::Declarations::InverseAttribute)

        walk_expression(attribute.expression, schema, bindings) if attribute.expression
      end

      def walk_unique_rule(rule, schema, bindings)
        Array(rule.attributes).each do |attribute|
          case attribute
          when Model::References::AttributeReference
            walk_attribute_reference(attribute, schema, bindings)
          when Model::References::GroupReference
            walk_group_reference(attribute, schema, bindings)
          end
        end
      end

      def walk_supertype_attribute(node, schema, bindings)
        case node
        when Model::References::AttributeReference
          walk_attribute_reference(node, schema, bindings)
        when Model::References::GroupReference
          walk_group_reference(node, schema, bindings)
        when Model::References::SimpleReference
          walk_supertype_attribute_ref(node.id, schema)
        else
          walk_expression(node, schema, bindings)
        end
      end

      def walk_supertype_attribute_ref(id, schema)
        # `SELF\supertype.attr`: the entity after SELF is a supertype
        # reference; a bare name in a supertype attribute declaration is
        # the entity itself.
        resolve_entity_reference(id, schema) unless id.to_s.casecmp?("SELF")
      end

      def walk_attribute_reference(node, schema, bindings)
        ref = node.ref
        case ref
        when Model::References::GroupReference
          walk_group_reference(ref, schema, bindings)
        when Model::References::SimpleReference
          unless ref.id.to_s.casecmp?("SELF")
            resolve_expression_reference(ref.id, schema, bindings)
          end
        when Model::ModelElement
          walk_expression(ref, schema, bindings)
        end
        # node.attribute is the attribute name, not a declaration reference.
      end

      def walk_group_reference(node, schema, bindings)
        walk_entity_ref_node(node.entity, schema, bindings) if node.entity
        ref = node.ref
        if ref.is_a?(Model::References::SimpleReference) &&
            !ref.id.to_s.casecmp?("SELF")
          resolve_expression_reference(ref.id, schema, bindings)
        end
      end

      def walk_supertype_expression(expression, schema, bindings)
        return unless expression

        walk_entity_mode(expression, schema, bindings)
      end

      def walk_entity_mode(node, schema, bindings)
        case node
        when Model::References::SimpleReference
          resolve_entity_reference(node.id, schema)
        when String
          resolve_entity_reference(node, schema)
        when Model::ModelElement
          each_model_child(node) do |child|
            walk_entity_mode(child, schema, bindings)
          end
        end
      end

      def walk_entity_ref_node(node, schema, bindings)
        case node
        when Model::References::SimpleReference
          resolve_entity_reference(node.id, schema)
        when String
          resolve_entity_reference(node, schema)
        when Model::References::GroupReference
          walk_group_reference(node, schema, bindings)
        when Model::ModelElement
          walk_entity_mode(node, schema, bindings)
        end
      end

      def walk_type(node, schema, bindings)
        case node
        when nil
          nil
        when Model::References::SimpleReference
          resolve_type_reference(node.id, schema)
        when Model::DataTypes::Select
          walk_type(node.based_on, schema, bindings) if node.based_on
          Array(node.items).each { |item| walk_type(item, schema, bindings) }
        when Model::DataTypes::Enumeration
          walk_type(node.based_on, schema, bindings) if node.based_on
        when Model::DataTypes::List, Model::DataTypes::Set,
             Model::DataTypes::Bag, Model::DataTypes::Array
          walk_type(node.base_type, schema, bindings) if node.base_type
          walk_expression(node.bound1, schema, bindings) if node.bound1
          walk_expression(node.bound2, schema, bindings) if node.bound2
        when Model::DataTypes::Aggregate
          walk_type(node.base_type, schema, bindings) if node.base_type
        when Model::DataTypes::String, Model::DataTypes::Binary
          walk_expression(node.width, schema, bindings) if node.width
        when Model::ModelElement
          each_model_child(node) { |child| walk_type(child, schema, bindings) }
        end
      end

      def walk_expression(node, schema, bindings)
        case node
        when nil
          nil
        when Model::References::SimpleReference
          resolve_expression_reference(node.id, schema, bindings)
        when Model::References::AttributeReference
          walk_attribute_reference(node, schema, bindings)
        when Model::References::GroupReference
          walk_group_reference(node, schema, bindings)
        when Model::References::IndexReference
          walk_expression(node.ref, schema, bindings)
          walk_expression(node.index1, schema, bindings)
          walk_expression(node.index2, schema, bindings)
        when Model::Expressions::FunctionCall
          walk_function_reference(node.function, schema, bindings)
          Array(node.parameters).each do |param|
            walk_expression(param, schema, bindings)
          end
        when Model::Expressions::EntityConstructor
          walk_entity_ref_node(node.entity, schema, bindings) if node.entity
          Array(node.parameters).each do |param|
            walk_expression(param, schema, bindings)
          end
        when Model::Expressions::QueryExpression
          walk_expression(node.aggregate_source, schema, bindings)
          inner = with_binding(bindings, node.id)
          walk_expression(node.expression, schema, inner)
        when Model::Statements::Alias
          walk_expression(node.expression, schema, bindings)
          inner = with_binding(bindings, node.id)
          Array(node.statements).each do |statement|
            walk_expression(statement, schema, inner)
          end
        when Model::Statements::Repeat
          walk_expression(node.bound1, schema, bindings)
          walk_expression(node.bound2, schema, bindings)
          walk_expression(node.increment, schema, bindings)
          inner = with_binding(bindings, node.id)
          walk_expression(node.while_expression, schema, inner)
          walk_expression(node.until_expression, schema, inner)
          Array(node.statements).each do |statement|
            walk_expression(statement, schema, inner)
          end
        when Model::Statements::ProcedureCall
          walk_function_reference(node.procedure, schema, bindings)
          Array(node.parameters).each do |param|
            walk_expression(param, schema, bindings)
          end
        when Model::ModelElement
          each_model_child(node) do |child|
            walk_expression(child, schema, bindings)
          end
        end
      end

      def with_binding(bindings, id)
        return bindings if id.nil?

        bindings.merge(id.safe_downcase => true)
      end

      def walk_function_reference(node, schema, bindings)
        return if node.nil?

        case node
        when Model::References::SimpleReference
          resolve_function_reference(node.id, schema)
        when String
          resolve_function_reference(node, schema)
        when Model::ModelElement
          walk_expression(node, schema, bindings)
        end
      end

      def each_model_child(node)
        cache = Model::ModelElement.traversal_attributes_cache
        attributes = cache[node.class] ||
          node.class.traversal_attributes(cache)
        attributes.each do |symbol|
          next if symbol == :remark_items

          value = node.public_send(symbol)
          case value
          when Array
            value.each { |child| yield child if child.is_a?(Model::ModelElement) }
          when Model::ModelElement
            yield value
          end
        end
      end

      # ---- reference resolution ----

      def resolve_type_reference(id, schema)
        text = reference_text(id)
        return if text.nil?
        return if @walker_local_names&.key?(text.safe_downcase)

        binding = lookup_reference(text, schema)
        return if binding == :builtin

        if binding
          record_binding(schema, binding)
        else
          record_unresolved(schema, @walker_declaration, text, "type")
        end
      end

      def resolve_entity_reference(id, schema)
        text = reference_text(id)
        return if text.nil?
        return if @walker_local_names&.key?(text.safe_downcase)

        binding = lookup_reference(text, schema)
        return if binding == :builtin

        if binding
          record_binding(schema, binding)
        else
          record_unresolved(schema, @walker_declaration, text, "entity")
        end
      end

      def resolve_function_reference(id, schema)
        text = reference_text(id)
        return if text.nil?
        return if @walker_local_names&.key?(text.safe_downcase)

        binding = lookup_reference(text, schema)
        return if binding == :builtin

        if binding
          record_binding(schema, binding)
        else
          record_unresolved(schema, @walker_declaration, text, "function")
        end
      end

      def resolve_expression_reference(id, schema, bindings)
        text = reference_text(id)
        return if text.nil?

        key = text.safe_downcase
        return if bindings&.key?(key)
        return if @walker_local_names&.key?(key)

        binding = lookup_reference(text, schema)
        return if binding == :builtin

        if binding
          record_binding(schema, binding)
        elsif repository_attribute_names.key?(key)
          nil
        else
          record_unresolved(schema, @walker_declaration, text, "expression")
        end
      end

      def reference_text(id)
        text = id.to_s.strip
        return nil if text.empty? || text == "?" || text == "*"

        text
      end

      def lookup_reference(text, schema)
        binding = resolve_name(schema, text)
        return binding if binding

        key = text.safe_downcase
        return :builtin if Expressir::Express::Checker::BUILTIN_MAP.key?(key)

        nil
      end

      def repository_attribute_names
        @repository_attribute_names ||= begin
          names = {}
          seen_schemas = {}.compare_by_identity
          @by_name.each_value do |schema|
            next if seen_schemas.key?(schema)

            seen_schemas[schema] = true
            Array(schema.entities).each do |entity|
              entity_attributes(entity).each do |attribute|
                names[attribute.id.safe_downcase] = true if attribute.id
              end
            end
          end
          names
        end
      end

      def entity_attributes(entity)
        seen = {}.compare_by_identity
        result = []
        [*Array(entity.attributes), *Array(entity.derived_attributes),
         *Array(entity.inverse_attributes)].each do |attribute|
          next if seen.key?(attribute)

          seen[attribute] = true
          result << attribute
        end
        result
      end

      def collect_entity_bindings(entity, schema, bindings, seen)
        return if seen.key?(entity)

        seen[entity] = true
        entity_attributes(entity).each do |attribute|
          bindings[attribute.id.safe_downcase] = true if attribute.id
        end
        Array(entity.subtype_of).each do |ref|
          id = ref.is_a?(String) ? ref : ref&.id
          next if id.nil?

          binding = resolve_name(schema, id)
          next unless binding
          next unless binding.declaration.is_a?(Model::Declarations::Entity)

          collect_entity_bindings(binding.declaration,
                                  binding.defining_schema, bindings, seen)
        end
      end

      def collect_local_names(declaration)
        names = {}
        names[declaration.id.safe_downcase] = true if declaration.id
        if declaration.is_a?(Model::Declarations::Type)
          Array(declaration.enumeration_items).each do |item|
            names[item.id.safe_downcase] = true if item.id
          end
        end
        collect_nested_decl_names(declaration, names)
        names
      end

      def collect_nested_decl_names(node, names)
        case node
        when Model::Declarations::Function, Model::Declarations::Procedure,
             Model::Declarations::Rule
          %i[types entities functions procedures constants
             subtype_constraints].each do |collection|
            Array(node.public_send(collection)).each do |child|
              names[child.id.safe_downcase] = true if child.id
              if child.is_a?(Model::Declarations::Type)
                Array(child.enumeration_items).each do |item|
                  names[item.id.safe_downcase] = true if item.id
                end
              end
              collect_nested_decl_names(child, names)
            end
          end
        end
      end

      # ---- slice model / manifest construction ----

      BuiltSchema = Struct.new(:model, :manifest, :schema, :declarations,
                               :interfaces, keyword_init: true)

      def check_strict!
        return unless @strict && @unresolved.any?

        sample = @unresolved.first(5).map do |entry|
          "#{entry['reference']} (#{entry['schema']}.#{entry['declaration']})"
        end.join(", ")
        raise UnresolvedReferenceError.new(
          "slice of schema '#{@root_schema.id}' has #{@unresolved.size} " \
          "unresolved reference(s): #{sample}",
          unresolved: @unresolved,
        )
      end

      def ordered_schemas
        root = @root_schema
        dependencies = @included.keys.reject do |schema|
          root_schema?(schema)
        end.sort_by { |schema| [schema.id.to_s.safe_downcase, schema.id.to_s] }
        [root, *dependencies]
      end

      def root_schema?(schema)
        schema.equal?(@root_schema) || same_schema_id?(schema, @root_schema)
      end

      def order_declarations(schema, included)
        by_identity = {}.compare_by_identity
        included.each_key { |decl| by_identity[decl] = decl }
        constants = ordered_constants(schema, by_identity)
        non_constants = included.keys.grep_v(Model::Declarations::Constant)
        ordered = order_non_constants(schema, non_constants, by_identity)
        [constants, ordered]
      end

      def ordered_constants(schema, by_identity)
        ordered = Array(schema.constants).filter_map do |constant|
          by_identity[constant] if by_identity.key?(constant)
        end
        extras = by_identity.values.select do |decl|
          decl.is_a?(Model::Declarations::Constant) &&
            ordered.none? { |item| item.equal?(decl) }
        end
        ordered + extras.sort_by do |decl|
          [decl.id.to_s.safe_downcase, decl.id.to_s]
        end
      end

      def order_non_constants(schema, non_constants, by_identity)
        order = Array(schema.declaration_order)
        return canonical_order(schema, by_identity) if order.empty?

        remaining = non_constants.dup
        ordered = []
        order.each do |id|
          index = remaining.index { |decl| decl.id.to_s == id.to_s }
          if index.nil?
            index = remaining.index do |decl|
              decl.id.to_s.safe_downcase == id.to_s.safe_downcase
            end
          end
          ordered << remaining.delete_at(index) if index
        end
        ordered.concat(remaining.sort_by { |decl| declaration_sort_tuple(decl) })
        ordered
      end

      def canonical_order(schema, by_identity)
        ordered = []
        GROUPED_COLLECTION_ORDER.each do |collection|
          Array(schema.public_send(collection)).each do |decl|
            next unless by_identity.key?(decl)
            next if ordered.any? { |item| item.equal?(decl) }

            ordered << decl
          end
        end
        extras = by_identity.values.select do |decl|
          !decl.is_a?(Model::Declarations::Constant) &&
            ordered.none? { |item| item.equal?(decl) }
        end
        ordered + extras.sort_by { |decl| declaration_sort_tuple(decl) }
      end

      def declaration_sort_tuple(declaration)
        collection = KIND_COLLECTIONS[declaration_kind(declaration)]
        [
          GROUPED_COLLECTION_ORDER.index(collection) ||
            GROUPED_COLLECTION_ORDER.length,
          declaration.id.to_s.safe_downcase,
          declaration.id.to_s,
        ]
      end

      # Parents the sliced schemas in one in-memory ExpFile and resolves
      # their references against each other, so the returned slice models
      # carry the same base_path resolution as a fresh parse (the emitted
      # text is parsed and checked independently as well).
      def wire_and_resolve!(built)
        container = Model::ExpFile.new
        models = built.map(&:model)
        container.schemas = models
        models.each { |model| model.wire_parents(container) }
        Expressir::Express::ResolveReferencesModelVisitor.new.visit(container)
        container
      end

      def build_slice_schema(schema)
        included = @included[schema] || {}.compare_by_identity
        constants, non_constants = order_declarations(schema, included)
        emitted = constants + non_constants
        interface_plans = build_interface_plans(schema)
        interface_hashes = []
        item_remarks = []
        interface_plans.each do |plan|
          interface_hashes << interface_hash(plan)
          item_remarks << plan.items.map do |item_plan|
            next nil unless item_plan.original_item

            remarks = Array(item_plan.original_item.untagged_remarks)
            remarks.empty? ? nil : remarks
          end
        end

        schema_hash = schema_metadata_hash(schema, non_constants)
        schema_hash["interfaces"] = interface_hashes
        schema_hash.merge!(collections_hash(emitted))
        model = Model::Declarations::Schema.from_hash(schema_hash)
        restore_item_remarks!(model, item_remarks)

        manifest = {
          "id" => schema.id,
          "role" => root_schema?(schema) ? "root" : "dependency",
          "source" => schema.file,
          "declarations" => emitted.map do |decl|
            declaration_manifest(schema, decl)
          end,
          "interfaces" => interface_plans.map { |plan| interface_manifest(plan) },
        }.compact
        BuiltSchema.new(model: model, manifest: manifest, schema: schema,
                        declarations: emitted, interfaces: interface_plans)
      end

      def schema_metadata_hash(schema, non_constants)
        hash = {
          "_class" => "Expressir::Model::Declarations::Schema",
          "id" => schema.id,
          "file" => schema.file,
          "header" => schema.header,
          "remarks" => Array(schema.remarks),
          "remark_items" => Array(schema.remark_items).map(&:to_hash),
          "version" => schema.version&.to_hash,
          "declaration_order" => non_constants.map(&:id),
        }.compact
        untagged = schema_untagged_remarks_hash(schema)
        hash["untagged_remarks"] = untagged if untagged
        hash
      end

      def schema_untagged_remarks_hash(schema)
        remarks = Array(schema.untagged_remarks)
        return nil if remarks.empty?

        probe = Model::Declarations::Schema.new(
          id: schema.id, untagged_remarks: remarks,
        )
        probe.to_hash["untagged_remarks"]
      end

      def collections_hash(emitted)
        {
          "constants" => emitted.grep(Model::Declarations::Constant).map(&:to_hash),
          "types" => emitted.grep(Model::Declarations::Type).map(&:to_hash),
          "entities" => emitted.grep(Model::Declarations::Entity).map(&:to_hash),
          "subtype_constraints" => emitted.grep(Model::Declarations::SubtypeConstraint).map(&:to_hash),
          "functions" => emitted.grep(Model::Declarations::Function).map(&:to_hash),
          "rules" => emitted.grep(Model::Declarations::Rule).map(&:to_hash),
          "procedures" => emitted.grep(Model::Declarations::Procedure).map(&:to_hash),
        }
      end

      def restore_item_remarks!(model, matrix)
        Array(model.interfaces).each_with_index do |interface, index|
          remarks_for_interface = matrix[index] || []
          Array(interface.items).each_with_index do |item, item_index|
            remarks = remarks_for_interface[item_index]
            next if remarks.nil? || remarks.empty?

            item.untagged_remarks = remarks
          end
        end
      end

      def build_interface_plans(schema)
        requirements = (@requirements[schema] || {}).values
        requirements = requirements.sort_by do |requirement|
          [requirement.kind.to_s.safe_downcase,
           requirement.target_schema.id.to_s.safe_downcase,
           requirement.orig_id.to_s.safe_downcase,
           requirement.local_name.to_s.safe_downcase]
        end
        plans = []
        plan_by_interface = {}.compare_by_identity
        Array(schema.interfaces).each do |interface|
          plan = InterfacePlan.new(
            kind: interface.kind,
            target_id: interface_schema_name(interface).to_s,
            original: interface,
            items: [],
            item_keys: {},
          )
          plans << plan
          plan_by_interface[interface] = plan
        end
        requirements.each do |requirement|
          plan = plan_for_requirement(requirement, plans, plan_by_interface)
          add_plan_item(plan, requirement)
        end
        active = plans.reject { |plan| plan.items.empty? }
        active.each do |plan|
          plan.items.sort_by! do |item_plan|
            if item_plan.original_item
              [0, item_plan.source_index.to_i]
            else
              [1, item_plan.local_name.to_s.safe_downcase,
               item_plan.orig_id.to_s.safe_downcase]
            end
          end
        end
        originals = active.select(&:original)
        synthesized = active.reject(&:original).sort_by do |plan|
          [plan.target_id.to_s.safe_downcase, plan.kind.to_s]
        end
        originals + synthesized
      end

      def plan_for_requirement(requirement, plans, plan_by_interface)
        if requirement.interface
          direct = plan_by_interface[requirement.interface]
          if direct && direct.kind == requirement.kind &&
              direct.target_id.to_s.casecmp?(requirement.target_schema.id.to_s)
            return direct
          end
        end
        existing = plans.find do |plan|
          plan.kind == requirement.kind &&
            plan.target_id.to_s.casecmp?(requirement.target_schema.id.to_s)
        end
        return existing if existing

        plan = InterfacePlan.new(
          kind: requirement.kind,
          target_id: requirement.target_schema.id.to_s,
          original: nil,
          items: [],
          item_keys: {},
        )
        plans << plan
        plan
      end

      def add_plan_item(plan, requirement)
        if requirement.item && plan.original &&
            requirement.interface.equal?(plan.original)
          add_original_item_plan(plan, requirement)
        else
          add_synthesized_item_plan(plan, requirement)
        end
      end

      def add_original_item_plan(plan, requirement)
        item = requirement.item
        orig_id = item_ref_id(item).to_s
        local = item_local_name(item).to_s
        key = [orig_id.safe_downcase, local.safe_downcase]
        return if plan.item_keys.key?(key)

        plan.item_keys[key] = true
        source_index = Array(plan.original.items).index do |candidate|
          candidate.equal?(item)
        end
        plan.items << ItemPlan.new(
          orig_id: orig_id,
          alias_id: item.id,
          original_item: item,
          local_name: local,
          defined_in: requirement.target_schema.id.to_s,
          via: requirement.via.map { |hop| hop.foreign_schema.id.to_s },
          source_index: source_index || plan.items.length,
        )
      end

      def add_synthesized_item_plan(plan, requirement)
        orig_id = requirement.declaration.id.to_s
        local = requirement.local_name.to_s
        key = [orig_id.safe_downcase, local.safe_downcase]
        return if plan.item_keys.key?(key)

        plan.item_keys[key] = true
        plan.items << ItemPlan.new(
          orig_id: orig_id,
          alias_id: local.casecmp?(orig_id) ? nil : local,
          original_item: nil,
          local_name: local,
          defined_in: requirement.target_schema.id.to_s,
          via: requirement.via.map { |hop| hop.foreign_schema.id.to_s },
          source_index: nil,
        )
      end

      def interface_hash(plan)
        item_hashes = plan.items.map do |item_plan|
          if item_plan.original_item
            item_plan.original_item.to_hash
          else
            hash = {
              "_class" => "Expressir::Model::Declarations::InterfaceItem",
              "ref" => {
                "_class" => "Expressir::Model::References::SimpleReference",
                "id" => item_plan.orig_id,
              },
            }
            hash["id"] = item_plan.alias_id if item_plan.alias_id
            hash
          end
        end
        if plan.original
          hash = plan.original.to_hash
          hash["items"] = item_hashes
          hash["schema"] = {
            "_class" => "Expressir::Model::References::SimpleReference",
            "id" => plan.target_id,
          }
          hash
        else
          {
            "_class" => "Expressir::Model::Declarations::Interface",
            "kind" => plan.kind,
            "schema" => {
              "_class" => "Expressir::Model::References::SimpleReference",
              "id" => plan.target_id,
            },
            "items" => item_hashes,
          }
        end
      end

      def interface_manifest(plan)
        {
          "kind" => plan.kind,
          "schema" => plan.target_id,
          "items" => plan.items.map do |item_plan|
            entry = {
              "name" => item_plan.orig_id,
              "as" => item_plan.alias_id,
              "defined_in" => item_plan.defined_in,
            }
            entry["via"] = item_plan.via if item_plan.via.length > 1
            entry
          end,
        }
      end

      def declaration_manifest(schema, declaration)
        edges = Array(@edges[schema]&.[](declaration))
        dependencies = edges.sort_by do |edge|
          [edge["schema"].to_s.safe_downcase, edge["kind"].to_s,
           edge["id"].to_s.safe_downcase]
        end.uniq
        {
          "kind" => declaration_kind(declaration),
          "id" => declaration.id,
          "dependencies" => dependencies,
        }
      end

      def build_manifest(built)
        missing = missing_schemas_for(built)
        declaration_count = built.sum { |entry| entry.declarations.length }
        interface_count = built.sum { |entry| entry.interfaces.length }
        item_count = built.sum do |entry|
          entry.interfaces.sum { |plan| plan.items.length }
        end
        dependency_count = built.sum do |entry|
          entry.manifest["declarations"].sum do |decl|
            decl["dependencies"].length
          end
        end
        {
          "manifest_version" => 1,
          "root_schema" => @root_schema.id,
          "roots" => @root_entries.map do |entry|
            {
              "schema" => entry.schema.id,
              "kind" => entry.kind,
              "id" => entry.id,
            }
          end,
          "schemas" => built.map(&:manifest),
          "unresolved" => @unresolved,
          "missing_schemas" => missing,
          "stats" => {
            "schemas" => built.length,
            "declarations" => declaration_count,
            "roots" => @root_entries.length,
            "interfaces" => interface_count,
            "interface_items" => item_count,
            "dependencies" => dependency_count,
            "unresolved" => @unresolved.length,
            "missing_schemas" => missing.length,
          },
        }
      end

      def missing_schemas_for(built)
        names = {}
        @missing_schemas.each do |name|
          names[name.to_s.safe_downcase] ||= name.to_s
        end
        built.each do |entry|
          Array(entry.schema.interfaces).each do |interface|
            target = interface_schema_name(interface)
            next if target.nil? || target.empty?
            next if schema_for_name(target)

            names[target.safe_downcase] ||= target
          end
        end
        names.values.sort_by { |name| [name.safe_downcase, name] }
      end
    end
  end
end
