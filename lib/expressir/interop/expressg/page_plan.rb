# frozen_string_literal: true

module Expressir
  module Interop
    module Expressg
      # Deterministic page plan for EXPRESS-G diagrams.
      #
      # The explicit plan reads the schema's `__expressg` remark items:
      # each remark string is one diagram block carrying an optional
      # `[[anchor]]`, an `image::...[]` path and, under `[.svgmap]`, the
      # ordered `* <<express:target>>; N` hotspot list. The automatic
      # plan (PagePlan.auto) partitions a schema's definitions into
      # deterministic pages by connected components and a size budget.
      class PagePlan
        include ModelSupport

        # One svgmap list entry: the raw ordinal token (Integer when
        # numeric, String for legacy name-form entries) and its parsed
        # target.
        class Occurrence
          attr_reader :ordinal, :ordinal_token, :target, :kind, :schema,
                      :definition, :anchor, :raw_line, :well_formed

          def initialize(ordinal_token:, target:, raw_line:, well_formed: true)
            @ordinal_token = ordinal_token.to_s
            @ordinal = @ordinal_token.match?(/\A\d+\z/) ? @ordinal_token.to_i : @ordinal_token
            @target = target.to_s
            @raw_line = raw_line
            @well_formed = well_formed
            parse_target
          end

          def numeric?
            @ordinal.is_a?(Integer)
          end

          def well_formed?
            @well_formed
          end

          def href
            @ordinal_token
          end

          def to_h
            {
              ordinal: @ordinal,
              ordinal_token: @ordinal_token,
              target: @target,
              kind: @kind,
              schema: @schema,
              definition: @definition,
              anchor: @anchor,
              well_formed: @well_formed,
            }
          end

          private

          def parse_target
            if @target.start_with?("express:")
              rest = @target.delete_prefix("express:")
              if rest.include?(".")
                @schema, @definition = rest.split(".", 2)
                @kind = :definition
              else
                @schema = rest
                @kind = :schema
              end
            elsif (match = @target.match(/\A(.+)_expg(\d+)\z/))
              @kind = :diagram
              @schema = match[1]
              @anchor = @target
            else
              @kind = :other
            end
          end
        end

        Diagnostic = Struct.new(:code, :message, :schema_id, :anchor, :details,
                                keyword_init: true) do
          def to_s
            location = [schema_id, anchor].compact.join(" / ")
            location.empty? ? "#{code}: #{message}" : "#{code}: #{message} [#{location}]"
          end
        end

        # One diagram/page block of a schema's `__expressg` remark.
        class Diagram
          attr_reader :schema_id, :index, :anchor, :has_anchor, :image,
                      :has_svgmap, :occurrences, :diagnostics, :raw,
                      :unparsed_lines

          # rubocop:disable-next Metrics/ParameterLists
          def initialize(schema_id:, index:, anchor:, has_anchor:, image:,
                         has_svgmap:, occurrences:, diagnostics:, raw:,
                         unparsed_lines: [])
            @schema_id = schema_id
            @index = index
            @anchor = anchor
            @has_anchor = has_anchor
            @image = image
            @has_svgmap = has_svgmap
            @occurrences = occurrences
            @diagnostics = diagnostics
            @raw = raw
            @unparsed_lines = unparsed_lines
          end

          # The ordinal tokens in source order (numeric ones as strings,
          # legacy name-form entries as their names).
          def ordinals
            @occurrences.map(&:ordinal_token)
          end

          def numeric_ordinals
            @occurrences.filter_map { |occurrence| occurrence.numeric? ? occurrence.ordinal : nil }
          end

          def non_numeric_ordinals
            @occurrences.reject(&:numeric?).map(&:ordinal_token)
          end

          def occurrences_by_target
            @occurrences.group_by(&:target)
          end

          def schema_level?
            return false if @occurrences.empty?

            @occurrences.any? { |occurrence| occurrence.kind == :schema } &&
              @occurrences.none? { |occurrence| occurrence.kind == :definition }
          end

          def entity_level?
            !schema_level?
          end

          # Structured reconstruction of the remark block: anchor,
          # svgmap marker, image path and ordinal list round-trip.
          def to_remark
            lines = []
            lines << "[[#{@anchor}]]" if @has_anchor
            lines << "[.svgmap]" if @has_svgmap
            lines << "===="
            lines << "image::#{@image}[]" if @image
            if @has_svgmap
              lines << ""
              @occurrences.each do |occurrence|
                lines << if occurrence.well_formed?
                           "* <<#{occurrence.target}>>; #{occurrence.ordinal_token}"
                         else
                           occurrence.raw_line
                         end
              end
              @unparsed_lines.each { |line| lines << line }
            end
            lines << "===="
            lines.join("\n")
          end

          def to_h
            {
              schema_id: @schema_id,
              index: @index,
              anchor: @anchor,
              has_anchor: @has_anchor,
              image: @image,
              has_svgmap: @has_svgmap,
              ordinals: ordinals,
              occurrences: @occurrences.map(&:to_h),
              diagnostics: @diagnostics.map(&:to_h),
            }
          end
        end

        # Automatic page plan: deterministic pages of definition keys
        # without `__expressg` remarks.
        class AutoPlan
          Page = Struct.new(:index, :page_number, :kind, :anchor, :schema_id,
                            :definition_keys, :schema_ids, :occurrences,
                            keyword_init: true)

          attr_reader :schema, :pages, :max_nodes

          def initialize(schema:, pages:, max_nodes:)
            @schema = schema
            @pages = pages
            @max_nodes = max_nodes
          end

          def auto?
            true
          end

          def schema_id
            schema.id.to_s
          end

          def diagrams
            pages
          end
        end

        attr_reader :diagrams, :diagnostics, :schema_id

        def self.from_schema(schema, base_dir: :default, known_schemas: nil,
                             repository: nil)
          dir = resolve_base_dir(schema, base_dir)
          known = resolve_known_schemas(schema, known_schemas, repository)
          plan = new(schema_id: schema.id.to_s, diagrams: [],
                     diagnostics: [], base_dir: dir, known_schemas: known)
          plan.load_schema(schema)
          plan
        end

        def self.from_repository(repository, base_dir: :default,
                                 known_schemas: nil)
          known = known_schemas ||
            Array(repository.schemas).compact.map { |schema| schema.id.to_s }
          plan = new(schema_id: nil, diagrams: [], diagnostics: [],
                     base_dir: nil, known_schemas: known)
          Array(repository.schemas).compact.each do |schema|
            dir = resolve_base_dir(schema, base_dir)
            plan.load_schema(schema, base_dir: dir)
          end
          plan
        end

        # Builds a plan from raw remark block strings for one schema.
        def self.from_remarks(schema_id:, remarks:, base_dir: nil,
                              known_schemas: nil)
          plan = new(schema_id: schema_id.to_s, diagrams: [],
                     diagnostics: [], base_dir: base_dir,
                     known_schemas: known_schemas)
          index = 0
          Array(remarks).each do |remark|
            index += 1
            plan.add_diagram(schema_id: schema_id.to_s, index: index,
                             body: remark.to_s, base_dir: base_dir,
                             known_schemas: known_schemas)
          end
          plan
        end

        # Deterministic automatic pagination of one schema.
        def self.auto(schema, max_nodes: 20, include_schema_level: false,
                      repository: nil)
          max_nodes = [max_nodes.to_i, 1].max
          ordered = ordered_definition_keys(schema)
          graph = EntityGraph.new(schema, repository: repository)
          local = ordered.to_h { |key| [key, true] }
          edges = graph.edges.select do |edge|
            local[edge.source_key] && local[edge.target_key]
          end
          components = connected_components(ordered, edges)
          pages = []
          page_number = 0
          if include_schema_level
            page_number += 1
            pages << AutoPlan::Page.new(
              index: page_number,
              page_number: page_number,
              kind: :schema,
              anchor: "#{schema.id}_expg#{page_number}",
              schema_id: schema.id.to_s,
              definition_keys: [],
              schema_ids: schema_level_ids(schema),
              occurrences: [],
            )
          end

          pack_components(components, ordered, max_nodes).each do |chunk|
            page_number += 1
            pages << AutoPlan::Page.new(
              index: page_number,
              page_number: page_number,
              kind: :entity,
              anchor: "#{schema.id}_expg#{page_number}",
              schema_id: schema.id.to_s,
              definition_keys: chunk,
              schema_ids: [],
              occurrences: [],
            )
          end
          AutoPlan.new(schema: schema, pages: pages, max_nodes: max_nodes)
        end

        def initialize(schema_id:, diagrams:, diagnostics:, base_dir:,
                       known_schemas:)
          @schema_id = schema_id
          @diagrams = diagrams
          @diagnostics = diagnostics
          @base_dir = base_dir
          @known_schemas = known_schemas
        end

        def auto?
          false
        end

        def diagrams_for(schema_id)
          @diagrams.select { |diagram| diagram.schema_id.casecmp?(schema_id.to_s) }
        end

        def diagnostics_for(schema_id)
          @diagnostics.select { |diagnostic| diagnostic.schema_id.to_s.casecmp?(schema_id.to_s) }
        end

        def missing_images
          @diagnostics.select { |diagnostic| diagnostic.code == :missing_image }
        end

        def non_contiguous
          @diagnostics.select { |diagnostic| diagnostic.code == :non_contiguous_ordinals }
        end

        def plain_blocks
          @diagnostics.select { |diagnostic| diagnostic.code == :missing_svgmap }
        end

        def unknown_schemas
          @diagnostics.select { |diagnostic| diagnostic.code == :unknown_schema }
        end

        def malformed_targets
          @diagnostics.select { |diagnostic| diagnostic.code == :malformed_target }
        end

        class << self
          private

          def resolve_base_dir(schema, base_dir)
            return base_dir unless base_dir == :default

            file = schema.respond_to?(:file) ? schema.file : nil
            file.is_a?(String) && !file.empty? ? File.dirname(file) : nil
          end

          def resolve_known_schemas(schema, known_schemas, repository)
            return known_schemas.map(&:to_s) if known_schemas

            container = repository || schema_container(schema)
            ids = if container.respond_to?(:schemas)
                    Array(container.schemas).compact.map { |entry| entry.id.to_s }
                  else
                    []
                  end
            ids.empty? ? nil : ids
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

          def definition_key_map(schema)
            map = {}
            Array(schema.entities).each do |entity|
              map[entity.id.to_s.downcase] = "entity:#{entity.id.to_s.downcase}"
            end
            Array(schema.types).each do |type|
              map[type.id.to_s.downcase] = "type:#{type.id.to_s.downcase}"
            end
            Array(schema.subtype_constraints).each do |constraint|
              map[constraint.id.to_s.downcase] =
                "sc:#{constraint.id.to_s.downcase}"
            end
            map
          end

          def ordered_definition_keys(schema)
            map = definition_key_map(schema)
            ordered = []
            Array(schema.declaration_order).each do |id|
              key = map[id.to_s.downcase]
              next unless key && !ordered.include?(key)

              ordered << key
            end
            map.each_value do |key|
              ordered << key unless ordered.include?(key)
            end
            ordered
          end

          def connected_components(ordered, edges)
            parent = ordered.to_h { |key| [key, key] }
            find = lambda do |node|
              current = node
              current = parent[current] while parent[current] != current
              current
            end
            edges.each do |edge|
              root_a = find.call(edge.source_key)
              root_b = find.call(edge.target_key)
              parent[root_a] = root_b unless root_a == root_b
            end
            groups = Hash.new { |hash, key| hash[key] = [] }
            ordered.each { |key| groups[find.call(key)] << key }
            groups.values.sort_by do |members|
              ordered.index(members.first)
            end
          end

          def pack_components(components, _ordered, max_nodes)
            chunks = components.flat_map do |members|
              if members.length <= max_nodes
                [members]
              else
                members.each_slice(max_nodes).to_a
              end
            end
            pages = []
            current = []
            chunks.each do |chunk|
              if chunk.length >= max_nodes
                pages << current unless current.empty?
                pages << chunk
                current = []
              elsif current.length + chunk.length <= max_nodes
                current += chunk
              else
                pages << current unless current.empty?
                current = chunk.dup
              end
            end
            pages << current unless current.empty?
            pages
          end

          def schema_level_ids(schema)
            ids = [schema.id.to_s]
            Array(schema.interfaces).each do |interface|
              name = interface_name(interface)
              next unless name
              next if ids.any? { |id| id.casecmp?(name) }

              ids << name
            end
            ids
          end

          def interface_name(interface)
            schema_ref = interface.schema
            return schema_ref if schema_ref.is_a?(String)

            schema_ref.respond_to?(:id) ? schema_ref.id : nil
          end
        end

        # Loads the `__expressg` remark blocks of one schema into the plan.
        def load_schema(schema, base_dir: @base_dir)
          items = Array(read(schema.remark_items))
            .select { |item| read(item.id) == "__expressg" }
          index = 0
          items.each do |item|
            Array(read(item.remarks)).each do |remark|
              index += 1
              add_diagram(schema_id: schema.id.to_s, index: index,
                          body: remark.to_s, base_dir: base_dir,
                          known_schemas: @known_schemas)
            end
          end
        end

        def add_diagram(schema_id:, index:, body:, base_dir:, known_schemas:)
          diagnostics = []
          has_anchor = !body.match(/\[\[([^\]]+)\]\]/).nil?
          anchor = body[/\[\[([^\]]+)\]\]/, 1]&.strip ||
            "#{schema_id}_expg#{index}"
          has_svgmap = body.each_line.any? { |line| line.strip == "[.svgmap]" }
          image = body[/^\s*image::([^\[\]]+?)\[\]\s*$/, 1]&.strip
          occurrences = []
          unparsed = []

          body.each_line do |line|
            stripped = line.strip
            next unless stripped.start_with?("*")

            strict = stripped.match(/\A\*\s+<<([^<>]*)>>\s*;\s*(\S+)\s*\z/)
            if strict
              occurrence = Occurrence.new(ordinal_token: strict[2],
                                          target: strict[1],
                                          raw_line: stripped,
                                          well_formed: true)
            else
              loose = stripped.match(/\A\*\s+<<(.*)>\s*;\s*(\S+)\s*\z/)
              unless loose
                unparsed << line.chomp
                diagnostics << Diagnostic.new(
                  code: :malformed_svgmap_line,
                  message: "unparseable svgmap list line: #{stripped}",
                  schema_id: schema_id,
                  anchor: anchor,
                  details: { line: stripped },
                )
                next
              end
              occurrence = Occurrence.new(ordinal_token: loose[2],
                                          target: loose[1],
                                          raw_line: stripped,
                                          well_formed: false)
            end
            occurrences << occurrence
            unless occurrence.well_formed?
              diagnostics << Diagnostic.new(
                code: :malformed_target,
                message: "svgmap item has a malformed cross-reference target or delimiter: #{stripped}",
                schema_id: schema_id,
                anchor: anchor,
                details: { target: occurrence.target,
                           ordinal: occurrence.ordinal,
                           line: stripped },
              )
            end
            check_known_schema(occurrence, schema_id, anchor, known_schemas,
                               diagnostics)
          end

          diagnostics.concat(block_diagnostics(
                               schema_id: schema_id, anchor: anchor,
                               has_svgmap: has_svgmap, image: image,
                               base_dir: base_dir, occurrences: occurrences,
                               body: body
                             ))
          diagram = Diagram.new(
            schema_id: schema_id,
            index: index,
            anchor: anchor,
            has_anchor: has_anchor,
            image: image,
            has_svgmap: has_svgmap,
            occurrences: occurrences,
            diagnostics: diagnostics,
            raw: body,
            unparsed_lines: unparsed,
          )
          @diagrams << diagram
          @diagnostics.concat(diagnostics)
          diagram
        end

        def check_known_schema(occurrence, schema_id, anchor, known_schemas,
                               diagnostics)
          return if known_schemas.nil? || occurrence.schema.nil?
          return if known_schemas.any? do |known|
            known.to_s.casecmp?(occurrence.schema)
          end

          diagnostics << Diagnostic.new(
            code: :unknown_schema,
            message: "svgmap item names schema `#{occurrence.schema}`, which is not declared in the repository",
            schema_id: schema_id,
            anchor: anchor,
            details: { schema: occurrence.schema,
                       target: occurrence.target },
          )
        end

        def block_diagnostics(schema_id:, anchor:, has_svgmap:, image:,
                              base_dir:, occurrences:, body:)
          diagnostics = []
          unless has_svgmap
            diagnostics << Diagnostic.new(
              code: :missing_svgmap,
              message: "diagram block has no [.svgmap] hotspot list",
              schema_id: schema_id,
              anchor: anchor,
              details: { image: image },
            )
          end
          diagnostics.concat(image_diagnostics(schema_id, anchor, image,
                                               base_dir))
          diagnostics.concat(ordinal_diagnostics(schema_id, anchor,
                                                 occurrences))
          if has_svgmap && occurrences.empty? && !body.include?("*")
            diagnostics << Diagnostic.new(
              code: :empty_svgmap,
              message: "diagram block has an empty [.svgmap] hotspot list",
              schema_id: schema_id,
              anchor: anchor,
              details: {},
            )
          end
          diagnostics
        end

        def image_diagnostics(schema_id, anchor, image, base_dir)
          if image.nil?
            return [Diagnostic.new(
              code: :missing_image,
              message: "diagram block names no image",
              schema_id: schema_id, anchor: anchor,
              details: { image: nil }
            )]
          end
          return [] if base_dir.nil?

          path = File.expand_path(image, base_dir)
          return [] if File.exist?(path)

          [Diagnostic.new(
            code: :missing_image,
            message: "diagram block names missing image `#{image}`",
            schema_id: schema_id, anchor: anchor,
            details: { image: image, path: path }
          )]
        end

        def ordinal_diagnostics(schema_id, anchor, occurrences)
          numeric = occurrences.filter_map do |occurrence|
            next unless occurrence.well_formed? && occurrence.numeric?

            occurrence.ordinal
          end
          return [] if numeric.empty?

          diagnostics = []
          duplicates = numeric.tally.select { |_ordinal, count| count > 1 }.keys
          unless duplicates.empty?
            diagnostics << Diagnostic.new(
              code: :duplicate_ordinal,
              message: "svgmap list repeats ordinal(s) #{duplicates.sort.inspect}",
              schema_id: schema_id, anchor: anchor,
              details: { ordinals: duplicates.sort }
            )
          end
          expected = (1..numeric.length).to_a
          return diagnostics if numeric.sort == expected

          missing = expected - numeric
          extra = numeric - expected
          diagnostics << Diagnostic.new(
            code: :non_contiguous_ordinals,
            message: "svgmap ordinals are not contiguous from 1 " \
                     "(count=#{numeric.length}, missing=#{missing.inspect}, " \
                     "extra=#{extra.inspect})",
            schema_id: schema_id, anchor: anchor,
            details: { ordinals: numeric, missing: missing, extra: extra }
          )
          diagnostics
        end
      end
    end
  end
end
