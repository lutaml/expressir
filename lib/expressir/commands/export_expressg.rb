# frozen_string_literal: true

require "thor"

require "fileutils"
require "json"

module Expressir
  module Commands
    # `expressir export-expressg`: emit an EXPRESS-G Annex D DIM 0.2
    # document — or its etassia-rendered SVG — for a schema of PATH
    # (expressir#1057).
    #
    # Without page options the entity-level (default) or schema-level
    # document is emitted. `--page N|all` selects page documents from the
    # schema's `__expressg` remark plan (automatic pagination when the
    # schema has no remarks); `--all-pages` uses the automatic page plan;
    # `--remark-plan` writes one SVG per `__expressg` block at its
    # `image::` path and emits a manifest.
    class ExportExpressg < Base
      include Expressir::Interop::Expressg::ModelSupport

      FORMATS = %w[dim svg].freeze
      SCOPES = %w[entity schema].freeze

      def run(path)
        @path = path
        validate_options!
        @repository = Expressir::Express::Parser.from_file(path)
        @schema = select_schema
        @base_dir = File.dirname(File.expand_path(path))
        @format = resolve_format

        if options[:remark_plan]
          run_remark_plan
        elsif options[:page] || options[:all_pages]
          run_pages
        else
          run_single
        end
      rescue Expressir::Interop::Expressg::Error => e
        raise Thor::Error, e.message
      end

      private

      # ---- options ----

      def validate_options!
        if options[:remark_plan] && (options[:page] || options[:all_pages])
          raise Thor::Error,
                "--remark-plan cannot be combined with --page or --all-pages"
        end
        if options[:all_pages] && options[:page] &&
            !options[:page].to_s.casecmp?("all")
          raise Thor::Error, "use either --page or --all-pages"
        end
        if options[:dry_run] && !options[:remark_plan]
          raise Thor::Error, "--dry-run requires --remark-plan"
        end
        if options[:output] && options[:output_dir]
          raise Thor::Error, "use either --output or --output-dir"
        end
        return unless options[:manifest] && !options[:remark_plan] &&
          !options[:output_dir]

        raise Thor::Error, "--manifest requires --output-dir (or --remark-plan)"
      end

      def resolve_format
        explicit = options[:format]
        if explicit.nil? || explicit.to_s.empty?
          return options[:remark_plan] ? "svg" : "dim"
        end

        format = explicit.to_s
        unless FORMATS.include?(format)
          raise Thor::Error, "format must be one of: #{FORMATS.join(', ')}"
        end
        if options[:remark_plan] && format != "svg"
          raise Thor::Error, "--remark-plan emits SVG page files; use --format svg"
        end

        format
      end

      def scope
        value = options[:scope]
        return "entity" if value.nil? || value.to_s.empty?

        value = value.to_s
        unless SCOPES.include?(value)
          raise Thor::Error, "scope must be one of: #{SCOPES.join(', ')}"
        end

        value
      end

      def select_schema
        schemas = Array(@repository.schemas).compact
        raise Thor::Error, "no schema in #{@path}" if schemas.empty?

        name = options[:schema]
        return schemas.first if name.nil? || name.to_s.empty?

        schema = schemas.find { |item| item.id.to_s.casecmp?(name.to_s) }
        raise Thor::Error, "no schema '#{name}' in #{@path}" unless schema

        schema
      end

      def known_schemas
        @known_schemas ||= Expressir::Interop::Expressg.known_schema_ids(
          @schema, repository: @repository
        )
      end

      # ---- single document ----

      def run_single
        document = if scope == "schema"
                     Expressir::Interop::Expressg.schema_level(
                       schema_level_entries, repository: @repository
                     )
                   else
                     Expressir::Interop::Expressg.entity_level(
                       @schema, repository: @repository
                     )
                   end
        name = document.dig("graph", "id")
        emit_documents([{ document: document, name: name, page: nil,
                          ordinals: [] }])
      end

      def schema_level_entries
        schemas = if options[:schema]
                    [@schema]
                  else
                    Array(@repository.schemas).compact
                  end
        ids = schemas.map { |item| item.id.to_s }
        entries = schemas.dup
        schemas.each do |item|
          interfaces(item).each do |interface|
            name = interface_schema_id(interface)
            next if name.nil?

            name = name.to_s
            next if ids.any? { |id| id.casecmp?(name) }

            entries << name
            ids << name
          end
        end
        entries
      end

      # ---- page documents ----

      def run_pages
        selection = resolve_page_selection
        plan = build_page_plan(options[:all_pages])
        warn_diagnostics(plan.diagnostics_for(@schema.id)) unless plan.auto?
        documents = Expressir::Interop::Expressg::Pages.new(
          @schema, plan: plan, repository: @repository
        ).export
        metadata = page_metadata(plan)
        metadata, documents = select_pages(metadata, documents, selection)
        items = metadata.zip(documents).map do |meta, document|
          { document: document, name: meta[:anchor], page: meta[:page],
            ordinals: meta[:ordinals] }
        end
        emit_documents(items, manifest: true, list: selection == :all)
      end

      def resolve_page_selection
        return :all if options[:all_pages]

        raw = options[:page]
        return :all if raw.nil? || raw.to_s.casecmp?("all")
        unless raw.to_s.match?(/\A\d+\z/)
          raise Thor::Error, "--page must be a page number or 'all'"
        end

        number = raw.to_i
        raise Thor::Error, "--page must be a positive page number" if number < 1

        number
      end

      def build_page_plan(auto)
        if auto
          return Expressir::Interop::Expressg::PagePlan.auto(
            @schema, repository: @repository
          )
        end

        plan = Expressir::Interop::Expressg::PagePlan.from_schema(
          @schema, base_dir: @base_dir, known_schemas: known_schemas,
                   repository: @repository
        )
        return plan if plan.diagrams_for(@schema.id).any?

        Expressir::Interop::Expressg::PagePlan.auto(
          @schema, repository: @repository
        )
      end

      def page_metadata(plan)
        if plan.auto?
          plan.pages.map do |page|
            { page: page.page_number, anchor: page.anchor, ordinals: [] }
          end
        else
          plan.diagrams_for(@schema.id).map do |diagram|
            { page: diagram.index, anchor: diagram.anchor,
              ordinals: diagram.ordinals }
          end
        end
      end

      def select_pages(metadata, documents, selection)
        return [metadata, documents] if selection == :all

        index = metadata.index { |entry| entry[:page] == selection }
        unless index
          pages = metadata.map { |entry| entry[:page] }.join(", ")
          raise Thor::Error,
                "no page #{selection} in schema #{@schema.id} (pages: #{pages})"
        end
        [[metadata[index]], [documents[index]]]
      end

      # ---- remark plan ----

      def run_remark_plan
        plan = Expressir::Interop::Expressg::RemarkPlan.new(
          @schema, repository: @repository, base_dir: @base_dir,
                   known_schemas: known_schemas
        )
        warn_diagnostics(plan.diagnostics)
        if plan.pages.empty?
          warn "expressg: no __expressg remark blocks in schema #{@schema.id}"
        end

        if options[:dry_run]
          rendered = plan.render_pages(renderer: renderer)
          rendered.each { |page| verify_hotspots(page) }
          write_or_print_manifest(rendered.map { |page| page[:entry] }, nil)
          return
        end

        root = options[:output_dir] || @base_dir
        entries = plan.write(root: root, renderer: renderer)
        default_manifest = if options[:output_dir]
                             File.join(options[:output_dir], "manifest.json")
                           end
        write_or_print_manifest(entries, default_manifest)
      end

      def verify_hotspots(rendered)
        page = rendered[:page]
        hrefs = rendered[:svg].scan(Expressir::Interop::Expressg::Corpus::HOTSPOT_PATTERN).flatten
        ordinals = page.ordinals.map(&:to_s)
        return if hrefs.sort == ordinals.sort

        missing = (ordinals - hrefs).uniq
        extra = (hrefs - ordinals).uniq
        raise Expressir::Interop::Expressg::Error,
              "SVG hotspots of #{page.diagram.anchor} do not match its " \
              "svgmap ordinals (missing=#{missing.inspect}, " \
              "extra=#{extra.inspect})"
      end

      # ---- emission ----

      def emit_documents(items, manifest: false, list: false)
        if options[:output_dir]
          write_documents_to_dir(items, manifest: manifest)
        elsif list && @format == "dim"
          write_documents_stdout(items)
        elsif items.size == 1
          write_single(items.first)
        else
          write_multiple_stdout(items)
        end
      end

      def write_documents_stdout(items)
        if options[:output]
          raise Thor::Error, "use --output-dir to write all pages"
        end

        documents = items.map { |item| item[:document] }
        $stdout.write("#{JSON.pretty_generate(documents)}\n")
      end

      def write_single(item)
        bytes = render_item(item)
        if options[:output]
          File.binwrite(options[:output], bytes)
          say "written to #{options[:output]}"
        else
          $stdout.write(bytes)
        end
      end

      def write_multiple_stdout(items)
        if @format == "svg"
          raise Thor::Error,
                "use --output-dir to write multiple SVG pages " \
                "(#{items.length} pages selected)"
        end
        if options[:output]
          raise Thor::Error, "use --output-dir to write multiple pages"
        end

        documents = items.map { |item| item[:document] }
        $stdout.write("#{JSON.pretty_generate(documents)}\n")
      end

      def write_documents_to_dir(items, manifest:)
        dir = File.expand_path(options[:output_dir])
        FileUtils.mkdir_p(dir)
        entries = items.map do |item|
          bytes = render_item(item)
          file = "#{sanitize_name(item[:name])}#{extension}"
          File.binwrite(File.join(dir, file), bytes)
          Expressir::Interop::Expressg.manifest_entry(
            path: file, bytes: bytes, page: item[:page],
            ordinals: item[:ordinals]
          )
        end
        if manifest
          write_or_print_manifest(entries, File.join(dir, "manifest.json"))
        else
          say "wrote #{entries.length} file(s) to #{dir}"
        end
      end

      def render_item(item)
        if @format == "svg"
          renderer.render(item[:document])
        else
          "#{Expressir::Interop::Expressg::Dim.json(item[:document])}\n"
        end
      end

      def renderer
        @renderer ||= Expressir::Interop::Expressg::Renderer.new
      end

      def extension
        @format == "svg" ? ".svg" : ".json"
      end

      def sanitize_name(name)
        text = name.to_s.gsub(/[^A-Za-z0-9_.-]/, "_")
        text.empty? || %w[. ..].include?(text) ? "page" : text
      end

      def write_or_print_manifest(entries, default_path)
        path = options[:manifest]
        path = default_path if path.nil? && default_path
        json = "#{JSON.pretty_generate(entries)}\n"
        if path.nil? || path == "-"
          $stdout.write(json)
        else
          FileUtils.mkdir_p(File.dirname(File.expand_path(path)))
          File.write(path, json)
          say "wrote #{entries.length} page(s); manifest: #{path}"
        end
      end

      def warn_diagnostics(diagnostics)
        Array(diagnostics).each do |diagnostic|
          warn "expressg: #{diagnostic}"
        end
      end
    end
  end
end
