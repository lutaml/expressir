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
      # Blocks without an `image::` path, and blocks whose `[.svgmap]`
      # list is empty or absent (no hotspot plan), cannot be written;
      # they are reported through {#diagnostics} (`missing_image`,
      # `empty_svgmap`, `missing_svgmap`) and skipped, so existing
      # diagram assets and remark data are never overwritten or edited
      # silently.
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

        # Pages that carry an `image::` path and at least one svgmap
        # occurrence: the ones {#write} renders and writes.
        def plannable_pages
          pages.select { |page| plannable?(page) }
        end

        # Pages with an `image::` path but no svgmap occurrence (plain
        # or empty-svgmap blocks): no hotspot plan exists, so {#write}
        # leaves their legacy assets untouched.
        def skipped_pages
          pages.reject { |page| page.path.nil? || page.path.to_s.empty? }
            .reject { |page| page.ordinals.any? }
        end

        # Renders every plannable page SVG through the etassia-backed
        # renderer without writing anything. Returns one Hash per page:
        # `{ page:, svg:, entry: }`.
        def render_pages(renderer: Renderer.new)
          plannable_pages.map { |page| render_page(page, renderer) }
        end

        # Renders every plannable page SVG through the etassia-backed
        # renderer and writes it at its `image::` path under `root`
        # (default: the `.exp` directory). Returns the manifest entries in
        # remark order.
        def write(root: nil, renderer: Renderer.new)
          target_root = resolve_root(root)
          targets = plannable_pages.to_h do |page|
            [page, target_path(target_root, page.path)]
          end
          targets.map do |page, target|
            rendered = render_page(page, renderer)
            FileUtils.mkdir_p(File.dirname(target))
            File.binwrite(target, rendered[:svg])
            rendered[:entry]
          end
        end

        private

        def render_page(page, renderer)
          svg = renderer.render(page.document)
          {
            page: page,
            svg: svg,
            entry: Expressg.manifest_entry(
              path: page.path, bytes: svg, page: page.page,
              ordinals: page.ordinals
            ),
          }
        end

        def plannable?(page)
          path = page.path
          return false if path.nil? || path.to_s.empty?

          page.ordinals.any?
        end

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
