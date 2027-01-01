require "find"
require "thor"

module Expressir
  module Commands
    # Common parser/discovery helpers shared by parity CLI commands
    # (expand, flatten, check, fix, dot, list, xref) — they all need:
    # list of files in the interface closure of a root file, and the
    # root schema parsed.
    #
    # Schema resolution order (per the ELF schema manifest directive):
    #   1. `--manifest PATH` — an ELF schema manifest explicitly defines
    #      where each schema lives; this is the primary mode.
    #   2. `--stepmod DIR` — explicit opt-in to the STEPmod directory
    #      convention (`schemas/**/<name>.exp`) as the fallback.
    #   3. Otherwise the file's own directory is used; a lookup failure
    #      warns and points at the two explicit modes.
    module ParityInputs
      module_function

      # Resolve the transitive interface closure of +root_path+. The queue
      # holds paths and `seen` guards by schema name: mutual USE FROM
      # cycles must terminate (this loop once span rounds forever on them,
      # re-reading the same files).
      #
      # Schemas declared inside an already-loaded file (a concatenated or
      # expanded artifact) satisfy their own interface names without an
      # external lookup: the closure never leaves the artifact for a
      # schema it already declares.
      def closure_paths(root_path, manifest: nil, stepmod: nil)
        index = schema_index(root_path, manifest: manifest, stepmod: stepmod)
        seen = { File.basename(root_path, ".exp").downcase => root_path }
        loaded = {}
        pending_missing = []
        queue = [root_path]
        until queue.empty?
          file = queue.shift
          next if loaded[file]

          loaded[file] = true
          source = File.read(file)
          register_declared_schemas(source, file, seen)
          closure_names(source).each do |dep|
            name = dep.downcase
            next if seen.key?(name) && seen[name] != :pending

            path = index&.[](name)
            unless path
              pending_missing << name
              seen[name] = :pending
              next
            end

            seen[name] = path
            queue << path unless loaded[path]
          end
        end
        missing = pending_missing.uniq.reject do |name|
          seen[name].is_a?(String)
        end
        unless missing.empty?
          raise Thor::Error,
                "expressir: schema(s) not found: #{missing.join(', ')}" \
                "#{resolver_hint(manifest, stepmod)}"
        end
        seen.values.grep(String).uniq
      end

      # A file may declare several schemas (multi-schema EXPRESS files):
      # interfaces naming any of them need no separate file lookup.
      # Remark text is stripped first so prose cannot register a schema.
      def register_declared_schemas(source, file, seen)
        strip_remarks(source).scan(/\bSCHEMA\s+(\w+)/i).flatten.each do |declared|
          key = declared.downcase
          seen[key] = file if !seen.key?(key) || seen[key] == :pending
        end
      end

      def resolver_hint(manifest, stepmod)
        if manifest
          " (not in schema manifest #{manifest})"
        elsif stepmod
          " (not found under STEPmod root #{stepmod})"
        else
          " - provide --manifest PATH (ELF schema manifest) or " \
            "--stepmod DIR to resolve them"
        end
      end

      # Schema-name → path index from the ELF schema manifest. An
      # explicitly given manifest that cannot be loaded is fatal (#455):
      # when the root has no interface dependencies the lookup would
      # never consult the index, so a typo'd --manifest would exit 0.
      def manifest_index(manifest_path)
        manifest = Expressir::SchemaManifest.from_file(manifest_path)
        manifest.schemas.to_h do |entry|
          [entry.id.downcase, entry.path]
        end
      rescue StandardError => e
        raise Thor::Error,
              "expressir: could not load schema manifest #{manifest_path}: #{e.message}"
      end

      # Schema-name → path index over a STEPmod checkout root (the
      # directory holding `schemas/`, or that directory itself).
      def stepmod_index(stepmod_dir)
        root = File.join(File.expand_path(stepmod_dir), "schemas")
        root = File.expand_path(stepmod_dir) unless File.directory?(root)
        h = {}
        Find.find(root) do |path|
          next unless path.end_with?(".exp")

          declared = File.read(path)[/\bSCHEMA\s+(\w+)/i, 1]
          h[declared.downcase] = path if declared
          h[File.basename(path, ".exp").downcase] ||= path
        end
        h
      end

      def schema_index(root_path, manifest: nil, stepmod: nil)
        return manifest_index(manifest) if manifest
        return stepmod_index(stepmod) if stepmod

        # Default: the file's own directory plus, when the root sits
        # inside a STEPmod checkout, its enclosing `schemas/` tree —
        # the layout wg12-step modules live in. Same-directory
        # declarations win over tree hits for the same schema name:
        # the file next to the root is the intentional one (#455).
        index = same_dir_index(root_path)
        ancestor = ancestor_schemas_dir(root_path)
        if ancestor
          tree = stepmod_index(File.dirname(ancestor))
          tree.update(index)
          index = tree
        end
        index
      end

      # Nearest ancestor directory NAMED `schemas`, or nil.
      def ancestor_schemas_dir(root_path)
        dir = File.dirname(File.expand_path(root_path))
        # dirname reaches a fixed point at the filesystem root: "/" on
        # POSIX, "D:/" (or a UNC root) on windows. Comparing against "/"
        # alone spun forever on windows - every rake run since this
        # shipped (e0f6651, 2026-09-24) burned the full 6h runner
        # budget in the first expand example (#487).
        until dir == "/" || dir == File.dirname(dir)
          return dir if File.basename(dir) == "schemas"

          dir = File.dirname(dir)
        end
        nil
      end

      def same_dir_index(root_path)
        dir = File.dirname(File.expand_path(root_path))
        h = {}
        Dir.glob(File.join(dir, "*.exp")).each do |path|
          # index by DECLARED schema name first (a file named arm.exp
          # may declare schema m_arm), basename as fallback
          declared = File.read(path)[/\bSCHEMA\s+(\w+)/i, 1]
          h[declared.downcase] = path if declared
          h[File.basename(path, ".exp").downcase] ||= path
        end
        h
      end

      # Interface names declared by +source+. Remark text is stripped
      # first: prose like "use from the main schema" must not spawn
      # phantom dependencies.
      def closure_names(source)
        code = strip_remarks(source)
        code.scan(/\bUSE\s+FROM\s+(\w+)/i).flatten.uniq +
          code.scan(/\bREFERENCE\s+FROM\s+(\w+)/i).flatten.uniq
      end

      def strip_remarks(source)
        source.gsub(/--[^\n]*/, "").gsub(/\(\*.*?\*\)/m, "")
      end

      # Whether +path+ declares at least one SCHEMA (remark text ignored).
      def schema_declared?(path)
        strip_remarks(File.read(path)).match?(/\bSCHEMA\s+\w+/i)
      end

      # Parse the interface closure of +root_path+ into one repository
      # (references skipped: graph/listing/xref consumers walk the model
      # themselves).
      def closure_repository(root_path, manifest: nil, stepmod: nil,
                             dialect: nil)
        repository = Expressir::Express::Parser.from_files(
          closure_paths(root_path, manifest: manifest, stepmod: stepmod),
          skip_references: true,
          max_processes: 1,
          dialect: dialect,
        )
        failed = Array(repository.files).count(&:nil?)
        if failed.positive?
          raise Thor::Error, "expressir: #{failed} file(s) failed to parse"
        end

        repository
      rescue Expressir::SchemaNotFoundError => e
        raise Thor::Error, "expressir: #{e.message}"
      end

      # Select the schema an operation roots at. With +requested+ (the
      # --schema value) the named schema anywhere in the repository wins;
      # otherwise a single schema declared in the root file is selected,
      # and a multi-schema root file requires an explicit --schema.
      def select_root_schema(repository, root_path, requested = nil)
        schemas = Array(repository.schemas).compact
        raise Thor::Error, "expressir: no schema in #{root_path}" if schemas.empty?

        unless requested.nil? || requested.to_s.empty?
          schema = schemas.find { |entry| entry.id.to_s.casecmp?(requested.to_s) }
          unless schema
            raise Thor::Error,
                  "expressir: no schema '#{requested}' in #{root_path} " \
                  "(available: #{schema_ids(schemas)})"
          end
          return schema
        end

        root = File.expand_path(root_path)
        root_schemas = schemas.select do |schema|
          schema.file && File.expand_path(schema.file.to_s) == root
        end
        root_schemas = schemas if root_schemas.empty?
        return root_schemas.first if root_schemas.size == 1

        raise Thor::Error,
              "expressir: #{root_path} declares #{root_schemas.size} schemas " \
              "(#{schema_ids(root_schemas)}); select one with --schema NAME"
      end

      def schema_ids(schemas)
        schemas.map { |schema| schema.id.to_s.downcase }.join(", ")
      end

      def root_schema(root_path, manifest: nil, stepmod: nil, dialect: nil)
        name = File.read(root_path)[/\bSCHEMA\s+(\w+)/, 1]
        # skip_references: longform generation and checking run their own
        # resolution; resolving every reference of a large closure here made
        # flatten crawl (minutes vs seconds).
        repo = Expressir::Express::Parser.from_files(
          closure_paths(root_path, manifest: manifest, stepmod: stepmod),
          skip_references: true,
          max_processes: 1,
          dialect: dialect,
        )
        [repo.schemas.find { |s| s.id&.downcase == name&.downcase }, repo]
      end
    end
  end
end
