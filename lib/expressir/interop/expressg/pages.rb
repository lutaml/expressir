# frozen_string_literal: true

module Expressir
  module Interop
    module Expressg
      # Composes page-level DIM 0.2 documents for a schema from a PagePlan
      # (explicit `__expressg` remark plan or automatic plan).
      #
      # Each page carries the Annex D title/description ("Complete entity
      # level diagram of ..." / "Complete schema level diagram of ...",
      # "Page X of N"), only the definitions assigned to the page, and
      # cross-page page references: the origin page gets a rounded box
      # `page,ref name` (the edge ends there), the target page gets a
      # rounded box `page,ref (origins)` attached to the referenced
      # definition with an open circle. Hotspot links from a `[.svgmap]`
      # list are attached to the matching symbol occurrences; duplicate
      # targets produce one symbol instance per listed occurrence.
      class Pages
        include ModelSupport

        PageSpec = Struct.new(:kind, :page_number, :index, :anchor, :schema_id,
                              :definition_keys, :schema_ids, :occurrences,
                              :title, :description, keyword_init: true)

        attr_reader :schema, :plan, :repository

        def initialize(schema, plan: nil, repository: nil, max_nodes: 20,
                       include_schema_level: false, base_dir: :default,
                       known_schemas: nil)
          @schema = schema
          @repository = repository || schema_container(schema)
          @plan = plan || default_plan(max_nodes, include_schema_level,
                                       base_dir, known_schemas)
          @specs = @plan.auto? ? auto_specs(@plan) : remark_specs(@plan)
          @assignment = build_page_assignment
          @cross = build_cross_page_refs
        end

        # Array<Hash> — one DIM 0.2 document per page.
        def export
          @specs.map { |spec| export_page(spec) }
        end

        def export_json
          Dim.json(export)
        end

        private

        def default_plan(max_nodes, include_schema_level, base_dir,
                         known_schemas)
          has_remarks = Array(read(schema.remark_items)).any? do |item|
            read(item.id) == "__expressg"
          end
          if has_remarks
            PagePlan.from_schema(schema, base_dir: base_dir,
                                         known_schemas: known_schemas,
                                         repository: repository)
          else
            PagePlan.auto(schema, max_nodes: max_nodes,
                                  include_schema_level: include_schema_level,
                                  repository: repository)
          end
        end

        def schema_container(schema)
          current = schema&.parent
          while current
            return current if current.respond_to?(:schemas) &&
              Array(current.schemas).compact.any?

            current = current.respond_to?(:parent) ? current.parent : nil
          end
          nil
        end

        def graph
          @graph ||= EntityGraph.new(schema, repository: repository)
        end

        # ---- specs ----

        def auto_specs(auto_plan)
          pages = auto_plan.pages
          counts = kind_counts(pages.map(&:kind))
          counters = Hash.new(0)
          pages.map do |page|
            counters[page.kind] += 1
            {
              kind: page.kind,
              page_number: page.page_number,
              index: page.index,
              anchor: page.anchor,
              schema_id: page.schema_id,
              definition_keys: page.definition_keys,
              schema_ids: page.schema_ids,
              occurrences: page.occurrences,
              title: page_title(page.kind, counters[page.kind], counts[page.kind]),
              description: page_description(page.kind, page.anchor),
            }
          end.map { |attrs| PageSpec.new(**attrs) }
        end

        def remark_specs(plan)
          diagrams = plan.diagrams_for(schema.id)
          kinds = diagrams.map { |diagram| diagram.schema_level? ? :schema : :entity }
          counts = kind_counts(kinds)
          counters = Hash.new(0)
          diagrams.zip(kinds).map do |diagram, kind|
            counters[kind] += 1
            definition_keys = if kind == :entity
                                entity_definition_keys(diagram)
                              else
                                []
                              end
            schema_ids = if kind == :schema
                           schema_target_ids(diagram)
                         else
                           []
                         end
            PageSpec.new(
              kind: kind,
              page_number: diagram.index,
              index: diagram.index,
              anchor: diagram.anchor,
              schema_id: diagram.schema_id,
              definition_keys: definition_keys,
              schema_ids: schema_ids,
              occurrences: diagram.occurrences,
              title: page_title(kind, counters[kind], counts[kind]),
              description: page_description(kind, diagram.anchor),
            )
          end
        end

        def kind_counts(kinds)
          counts = Hash.new(0)
          kinds.each { |kind| counts[kind] += 1 }
          counts
        end

        def page_title(kind, index, total)
          kind_text = kind == :schema ? "schema level" : "entity level"
          "Complete #{kind_text} diagram of #{schema.id} (Page #{index} of #{total})"
        end

        def page_description(kind, anchor)
          kind_text = kind == :schema ? "schema level" : "entity level"
          "EXPRESS-G #{kind_text} diagram of schema #{schema.id} (#{anchor})"
        end

        def entity_definition_keys(diagram)
          diagram.occurrences.filter_map do |occurrence|
            next unless occurrence.kind == :definition
            next unless occurrence.schema&.casecmp?(schema.id.to_s)

            graph.definition_key(occurrence.definition)
          end.uniq
        end

        def schema_target_ids(diagram)
          ids = diagram.occurrences.filter_map do |occurrence|
            occurrence.schema if occurrence.kind == :schema
          end
          ids = [schema.id.to_s] if ids.empty?
          ordered = []
          own = ids.find { |id| id.casecmp?(schema.id.to_s) }
          ordered << own if own
          ids.each do |id|
            next if ordered.any? { |existing| existing.casecmp?(id) }

            ordered << id
          end
          ordered
        end

        # ---- cross-page references ----

        def build_page_assignment
          assignment = {}
          @specs.select { |spec| spec.kind == :entity }.each do |spec|
            spec.definition_keys.each do |key|
              assignment[key] ||= spec.page_number
            end
          end
          assignment
        end

        # Returns { refs: { target_key => info }, origins_by_page: {
        #   origin_page => { target_key => info } } } where info carries
        # :page_number (target), :ref, :origins (array).
        def build_cross_page_refs
          refs = {}
          origins_by_page = Hash.new { |hash, key| hash[key] = {} }
          @specs.select { |spec| spec.kind == :entity }.each do |spec|
            origin_page = spec.page_number
            graph.edges.each do |edge|
              source_page = @assignment[edge.source_key]
              target_page = @assignment[edge.target_key]
              next unless source_page == origin_page
              next unless target_page && target_page != origin_page

              info = refs[edge.target_key]
              unless info
                next_ref = refs.values.count do |entry|
                  entry[:page_number] == target_page
                end + 1
                info = { page_number: target_page, ref: next_ref,
                         origins: [] }
                refs[edge.target_key] = info
              end
              info[:origins] << origin_page unless info[:origins].include?(origin_page)
              origins_by_page[origin_page][edge.target_key] = info
            end
          end
          { refs: refs, origins_by_page: origins_by_page }
        end

        def origin_connector_key(origin_page, info)
          "origin:#{origin_page}:#{info[:page_number]}:#{info[:ref]}"
        end

        def target_connector_key(page_number, info)
          "target:#{page_number}:#{info[:ref]}"
        end

        # ---- page export ----

        def export_page(spec)
          return export_schema_page(spec) if spec.kind == :schema

          export_entity_page(spec)
        end

        def export_schema_page(spec)
          occurrences = spec.occurrences
          ids = spec.schema_ids.dup
          ids = [schema.id.to_s] if ids.empty?
          entries = ids.map { |id| find_schema(id) || id }
          instances = nil
          unless occurrences.empty?
            instances = Hash.new { |hash, key| hash[key] = [] }
            occurrences.each do |occurrence|
              next unless occurrence.kind == :schema

              instances[occurrence.schema.downcase] << occurrence.href
            end
            instances = instances.to_h
          end
          SchemaLevel.new(
            entries,
            repository: repository,
            title: spec.title,
            description: spec.description,
            instances: instances,
            graph_id: "schema-#{schema.id}-page-#{spec.page_number}",
          ).export
        end

        def find_schema(name)
          return nil unless repository.respond_to?(:schemas)

          Array(repository.schemas).compact.find do |candidate|
            candidate.id.to_s.casecmp?(name.to_s)
          end
        end

        def export_entity_page(spec)
          builder = EntityPageBuilder.new(
            schema: schema,
            repository: repository,
            graph: graph,
            plan: @plan,
            spec: spec,
            assignment: @assignment,
            cross: @cross,
          )
          builder.export
        end
      end
    end
  end
end
