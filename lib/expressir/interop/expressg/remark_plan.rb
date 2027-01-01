# frozen_string_literal: true

require "fileutils"

module Expressir
  module Interop
    module Expressg
      # The `--remark-plan` pipeline (expressir#1057): one page DIM 0.2
      # document per `__expressg` remark block of a schema, written as an
      # SVG at the block's `image::` path relative to the `.exp`, with a
      # manifest entry `{path, sha256, page, ordinals}` per page.
      #
      # Blocks without an `image::` path cannot be written; they are
      # reported through {#diagnostics} (`missing_image`) and skipped, so
      # remark data is never edited silently.
      class RemarkPlan
        include ModelSupport

        Page = Struct.new(:diagram, :document, :path, :page, :ordinals,
                          keyword_init: true)

        attr_reader :schema, :repository, :base_dir, :plan

        def initialize(schema, repository: nil, base_dir: :default,
                       known_schemas: nil, plan: nil)
          @schema = schema
          @repository = repository
          @base_dir = resolve_base_dir(schema, base_dir)
          @plan = plan || PagePlan.from_schema(
            schema, base_dir: @base_dir,
                    known_schemas: known_schemas,
                    repository: repository
          )
          @diagrams = @plan.diagrams_for(schema.id)
          @documents = Pages.new(
            schema, plan: @plan, repository: repository
          ).export
          return if @documents.length == @diagrams.length

          raise Error, "page plan and page documents disagree " \
                       "(#{@diagrams.length} diagrams, #{@documents.length} documents)"
        end

        # One Page per `__expressg` block, in remark order: the block's
        # image:: path, page number, hotspot ordinals and DIM 0.2
        # document.
        def pages
          @pages ||= @diagrams.zip(@documents).map do |diagram, document|
            Page.new(
              diagram: diagram,
              document: document,
              path: diagram.image,
              page: diagram.index,
              ordinals: diagram.ordinals,
            )
          end
        end

        # PagePlan diagnostics for the schema.
        def diagnostics
          @plan.diagnostics_for(schema.id)
        end

        # Renders every page SVG through the etassia-backed renderer and
        # writes it at its `image::` path under `root` (default: the
        # `.exp` directory). Returns the manifest entries in remark
        # order.
        def write(root: nil, renderer: Renderer.new)
          target_root = resolve_root(root)
          pages.filter_map do |page|
            next if page.path.nil? || page.path.to_s.empty?

            target = target_path(target_root, page.path)
            svg = renderer.render(page.document)
            FileUtils.mkdir_p(File.dirname(target))
            File.binwrite(target, svg)
            Expressg.manifest_entry(
              path: page.path, bytes: svg, page: page.page,
              ordinals: page.ordinals
            )
          end
        end

        private

        def resolve_base_dir(schema, base_dir)
          return base_dir unless base_dir == :default

          file = read(schema.file)
          file.is_a?(String) && !file.empty? ? File.dirname(file) : nil
        end

        def resolve_root(root)
          root ||= base_dir
          if root.nil? || root.to_s.empty?
            raise Error,
                  "no output root: the input schema has no file directory " \
                  "and no output directory was given"
          end

          File.expand_path(root.to_s)
        end

        # image:: paths are relative to the .exp; never let one escape the
        # output root.
        def target_path(target_root, relative)
          target = File.expand_path(relative.to_s, target_root)
          prefix = target_root.end_with?(File::SEPARATOR) ? target_root : "#{target_root}#{File::SEPARATOR}"
          return target if target.start_with?(prefix)

          raise Error,
                "image path #{relative.inspect} escapes the output root " \
                "#{target_root}"
        end
      end
    end
  end
end
