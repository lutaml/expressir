# frozen_string_literal: true

module Expressir
  module Express
    # Builds and queries an index of model nodes by source position.
    #
    # One interface (`nearest_node_to`, `node_for_end_scope_at`, `each_node`),
    # one implementation. Extracted from RemarkAttacher so the tree-walk +
    # byte→line translation + nearest-node heuristics live in one place,
    # tested independently of any remark logic.
    #
    # Reference: ISO 10303-11 — the parser yields source spans on ModelElement
    # instances; this module turns those spans into a line-keyed index that
    # remark attachment can query.
    class NodePositionIndex
      EMPTY = [].freeze
      private_constant :EMPTY

      # Single source of truth for "what collections does this node have"
      # lives on the model — each class declares its own via the
      # `collection_attributes` macro. Resolved dynamically through
      # ModelElement's per-Ractor registry (never captured as a constant
      # value, which would be unshareable across Ractors); the
      # COLLECTION_REGISTRY constant remains available via const_missing.
      def self.const_missing(name)
        return Model::ModelElement.collection_registry if name == :COLLECTION_REGISTRY

        super
      end

      # The collection name the items of a SELECT list are indexed under.
      SELECT_ITEMS = :select_items

      # The collection names the references of a SUBTYPE_CONSTRAINT's
      # supertype expression are indexed under: an operand that a comma
      # follows in a ONEOF list, the last operand of the whole expression,
      # and the others (the operand of an operator, the last operand of an
      # inner ONEOF), which take no remark.
      SUPERTYPE_LISTED = :supertype_listed
      SUPERTYPE_FINAL = :supertype_final
      SUPERTYPE_OTHER = :supertype_other
      SUPERTYPE_OPERANDS = [SUPERTYPE_LISTED, SUPERTYPE_FINAL, SUPERTYPE_OTHER].freeze

      attr_reader :nodes

      # Semantic entries starting on `line` (node order).
      def starting_at(line)
        semantic_by_line[line] || EMPTY
      end

      # Semantic entries ending on `line` (node order).
      def ending_at(line)
        semantic_by_end_line[line] || EMPTY
      end

      # Semantic entries whose span covers `line` (node order within the
      # covering band).
      def spanning(line)
        band = line / BAND
        bands = span_bands
        return EMPTY unless bands.key?(band)

        bands[band].select { |n| line.between?(n[:line], n[:end_line]) }
      end

      # Semantic entries with end_line < line, ascending by end_line.
      def semantic_ending_before(line)
        sorted = semantic_by_end_line_list
        idx = sorted.bsearch_index { |n| n[:end_line] >= line } || sorted.size
        sorted[0...idx]
      end

      # The first semantic entry (smallest line), for preamble remarks.
      def first_semantic
        first_by_line = semantic_by_line.keys.min
        first_by_line && semantic_by_line[first_by_line]&.first
      end

      # The smallest line greater than `line` that a semantic node
      # starts on, capped at `limit` (the enclosing scope's end).
      def next_start_after(line, limit)
        semantic_by_line.keys.bsearch { |l| l > line }
          &.then { |l| l <= limit ? l : nil }
      end

      # Entries owned by `owner` within any of `collections`, in node order.
      # Identity-keyed: ownership is object identity (the tree-walker's
      # `.equal?` semantics), and value-equal model objects must not
      # collide.
      def children_in(owner, collections)
        per_collection = children_index[owner]
        return EMPTY unless per_collection

        entries = per_collection.values_at(*collections).compact.flatten(1)
        entries.sort_by { |n| node_order(n) }
      end

      def semantic_entries
        @semantic_entries ||=
          @nodes.select { |n| n[:line] && semantic?(n[:node]) }
      end

      # Non-vivifying: missed lookups must not materialize keys, or
      # `keys.min`-style queries see phantom lines.
      def semantic_by_line
        @semantic_by_line ||= begin
          h = {}
          semantic_entries.each { |n| (h[n[:line]] ||= []) << n }
          h
        end
      end

      def semantic_by_end_line
        @semantic_by_end_line ||= begin
          h = {}
          semantic_entries.each { |n| (h[n[:end_line]] ||= []) << n if n[:end_line] }
          h
        end
      end

      def semantic_by_end_line_list
        @semantic_by_end_line_list ||=
          semantic_entries.select { |n| n[:end_line] }.sort_by { |n| n[:end_line] }
      end

      def children_index
        @children_index ||= begin
          index = {}.compare_by_identity
          @nodes.each do |n|
            next unless n[:owner] && n[:line]

            per_owner = (index[n[:owner]] ||= {})
            (per_owner[n[:collection]] ||= []) << n
          end
          index
        end
      end

      def span_bands
        @span_bands ||= begin
          bands = Hash.new { |hash, key| hash[key] = [] }
          semantic_entries.each do |n|
            next unless n[:end_line]

            ((n[:line] / BAND)..(n[:end_line] / BAND)).each do |band|
              bands[band] << n
            end
          end
          bands
        end
      end

      BAND = 1024
      private_constant :BAND

      def initialize(model, line_map)
        @model = model
        @line_map = line_map
        @nodes = build_sorted_nodes
        @node_order = nil
      end

      # Measure with the ORIGINAL captured span (#653): `source` renders the
      # node through SourceFormatter, so formatter policy changes would drift
      # every derived end position and flip remark-attachment decisions.
      # The captured length is the builder's stripped capture; models built
      # without it (replays, older lanes) fall back to the rendered length.
      # Public: RemarkAttacher ranks same-line owners with it too.
      def self.span_length(node)
        node.source_length || node.source.to_s.length
      end

      # Returns the most-specific node whose span contains `remark_line`,
      # preferring same-line starts/ends, then smallest containing span.
      # Skips nodes that cannot own such a remark; see {#remark_scope?}.
      def nearest_node_to(remark_line)
        same_start = starting_at(remark_line).select { |n| owns_own_line_remark?(n) }
        return same_start.last[:node] if same_start.any?

        same_end = ending_at(remark_line).select { |n| owns_own_line_remark?(n) }
        return same_end.last[:node] if same_end.any?

        containing = spanning(remark_line).select { |n| owns_own_line_remark?(n) }

        if containing.any?
          exp_file_node = containing.find { |n| n[:node].is_a?(Model::ExpFile) }
          if exp_file_node
            first_schema_offset = exp_file_node[:node].schemas&.first&.source_offset
            if first_schema_offset && remark_line < @line_map.line_number(first_schema_offset)
              return exp_file_node[:node]
            end
          end
          # Prefer non-ExpFile nodes (Schema, Entity, etc.) over ExpFile
          # when both span the same range, since ExpFile is a file-level
          # container and remarks inside a schema belong to the schema.
          candidates = containing.reject { |n| n[:node].is_a?(Model::ExpFile) }
          candidates = containing if candidates.empty?
          candidates.min_by { |n| n[:end_line] - n[:line] }[:node]
        else
          before = semantic_ending_before(remark_line)
          if before.any?
            before.max_by { |n| n[:end_line] }[:node]
          else
            # Remark is before all nodes (e.g., preamble comment before SCHEMA).
            # Attach to the first semantic node.
            first_semantic&.dig(:node)
          end
        end
      end

      # Returns the node whose END_XXX declaration is on `remark_line`, when
      # the line text matches one of the END_XXX keywords. Used to attach
      # remarks that appear immediately after a scope closes.
      def node_for_end_scope_at(remark_line, line_content)
        node_type = case line_content
                    when /END_SCHEMA/i then Model::Declarations::Schema
                    when /END_ENTITY/i then Model::Declarations::Entity
                    when /END_TYPE/i then Model::Declarations::Type
                    when /END_FUNCTION/i then Model::Declarations::Function
                    when /END_PROCEDURE/i then Model::Declarations::Procedure
                    when /END_RULE/i then Model::Declarations::Rule
                    end
        return nil unless node_type

        candidates = (0..2).flat_map do |back|
          ending_at(remark_line - back)
        end.select do |n|
          n[:node].is_a?(node_type) &&
            n[:end_line] <= remark_line && n[:end_line] >= remark_line - 2
        end

        candidates.min_by { |n| node_order(n) }&.dig(:node) ||
          containing_node_of_type(node_type, remark_line)
      end

      # A comment on an END_XXX line whose scope's recorded end sits past
      # the line — remark items live between declarations, and their spans
      # push the owner's end_line beyond END_XXX — resolves by span
      # containment. Falls back to nil, not the first node of the type:
      # handing an unresolvable END_FUNCTION comment to the first function
      # piled every stray tail onto one owner (#609).
      def containing_node_of_type(type, line)
        semantic_entries
          .select { |n| n[:node].is_a?(type) && n[:end_line] && line.between?(n[:line], n[:end_line]) }
          .min_by { |n| node_order(n) }&.dig(:node)
      end

      private

      def node_order(entry)
        @node_order ||= begin
          map = {}.compare_by_identity
          @nodes.each_with_index { |n, i| map[n] = i }
          map
        end
        @node_order[entry]
      end

      def semantic?(node)
        !node.is_a?(Model::Repository) && !node.is_a?(Model::Cache)
      end

      # Whether a node can own a remark sitting on a line of its own.
      # Distinct from Model::TakesInlineRemark, which asks whether a node can
      # own a remark written AFTER it on the same line: a statement answers
      # yes to both; an interface clause only to that one.
      #
      # An interface clause is indexed (so a remark trailing it can find it
      # via the same-line lookup), but it encloses nothing: an own-line
      # remark below `REFERENCE FROM x;` introduces whatever comes next, and
      # giving it to the clause would both misplace it and lose it, since
      # nothing renders remarks there.
      def remark_scope?(node)
        semantic?(node) && !node.is_a?(Model::Declarations::Interface) &&
          !@supertype_operands&.key?(node)
      end

      # Whether an indexed node can own a remark sitting on a line of its
      # own. An item of a SELECT list cannot: it is written inside the
      # list, and only a remark placed on it (inline or leading) is written
      # there.
      def owns_own_line_remark?(entry)
        remark_scope?(entry[:node]) && entry[:collection] != SELECT_ITEMS
      end

      def build_sorted_nodes
        result = []
        collect_nodes(@model, result, Set.new)
        propagate_scope_ends(result)
        result.sort_by!.with_index { |n, i| [n[:position] || Float::INFINITY, i] }
        result
      end

      # Container captures are keyword-only slices (the builder's find_slice
      # grabs the leading keyword token), so a container's own span ends far
      # too early. A scope's true end covers its last descendant's end:
      # propagate child ends up over the DFS order (children are recorded
      # after their parent, so a reverse pass settles every child before
      # its parent reads it).
      def propagate_scope_ends(nodes)
        entries_by_node = {}.compare_by_identity
        nodes.each do |entry|
          entries_by_node[entry[:node]] = entry if entry[:line]
        end

        nodes.reverse_each do |entry|
          owner = entry[:owner]
          parent = entries_by_node[owner] if owner
          next unless parent
          next unless entry[:end_line] && parent[:end_line]

          parent[:end_line] = entry[:end_line] if entry[:end_line] > parent[:end_line]
        end
      end

      def collect_nodes(node, result, visited, owner: nil, collection: nil)
        return unless node
        return if visited.include?(node.object_id)

        visited.add(node.object_id)

        # `ModelElement#source` formats the node's whole subtree on first
        # read. The index only needs it as the span-length fallback: a
        # positioned node already carries its captured `source_length`
        # (both the wire and builder lanes set it), so probe the
        # formatted text only for nodes without one. Probing it for every
        # node made the index build O(nodes x subtree) and dominated the
        # LSP cold-open post-passes.
        if node.is_a?(Model::ModelElement) && node.source_offset &&
            (node.source_length || node.source)
          record_node_position(node, result, owner, collection)
        else
          result << { node: node, position: nil, line: nil, end_line: nil,
                      owner: owner, collection: collection }
        end

        collect_children(node, result, visited)
      end

      def record_node_position(node, result, owner, collection)
        pos = node.source_offset
        valid = position_valid?(pos, node)
        unless valid
          result << { node: node, position: nil, line: nil, end_line: nil,
                      owner: owner, collection: collection }
          return
        end

        line = @line_map.line_number(pos)
        end_line = @line_map.line_number(pos + self.class.span_length(node))

        result << { node: node, position: pos, line: line, end_line: end_line,
                    owner: owner, collection: collection }
      end

      # The parser returns source_offset=0 for leaf nodes (WhereRule) where
      # it cannot determine the actual position. Accept position=0 only when
      # the source is a declaration keyword line — those legitimately start
      # at the beginning of the file.
      def position_valid?(pos, node)
        return true if pos.positive?
        return false unless pos.zero?

        # The file's leading declaration (an ExpFile holding a schema, or
        # a schema itself) always renders starting with `SCHEMA`. Answer
        # without formatting it: formatting the root schema to read its
        # first keyword rendered the whole document on every index build
        # (the dominant cost on schemas whose SCHEMA starts at byte 0).
        return true if node.is_a?(Model::Declarations::Schema)
        return true if node.is_a?(Model::ExpFile) && Array(node.schemas).any?
        return false unless node.source

        node.source.to_s.start_with?(
          "SCHEMA", "ENTITY", "TYPE", "FUNCTION",
          "PROCEDURE", "RULE", "CONSTANT", "VARIABLE",
          "USE", "REFERENCE", "END_SCHEMA", "END_ENTITY",
          "END_TYPE", "END_FUNCTION", "END_PROCEDURE",
          "END_RULE", "END_CONSTANT", "END_VARIABLE"
        )
      end

      def collect_children(node, result, visited)
        if node.is_a?(Model::Declarations::Schema)
          Array(node.children).each do |c|
            collect_nodes(c, result, visited, owner: node, collection: :children)
          end
        end

        collect_supertype_operands(node, result, visited)

        each_collection_on(node) do |item, attr|
          collect_nodes(item, result, visited, owner: node, collection: attr)
        end

        # The items of a SELECT list are references, which no collection
        # carries. They are indexed under their TYPE so that a remark
        # inside the list finds the item it follows or precedes.
        return unless node.is_a?(Model::Declarations::Type) &&
          node.underlying_type.is_a?(Model::DataTypes::Select)

        Array(node.underlying_type.items).each do |item|
          collect_nodes(item, result, visited, owner: node, collection: SELECT_ITEMS)
        end
      end

      # The references of a supertype expression, which no collection
      # carries, are indexed under their SUBTYPE_CONSTRAINT so that a remark
      # inside the expression finds the operand it follows or precedes. An
      # operand encloses nothing, so it owns no remark on a line of its own.
      def collect_supertype_operands(node, result, visited)
        return unless node.is_a?(Model::Declarations::SubtypeConstraint)

        @supertype_operands ||= {}.compare_by_identity
        supertype_references(node.supertype_expression, true, false).each do |ref, collection|
          @supertype_operands[ref] = true
          collect_nodes(ref, result, visited, owner: node, collection: collection)
        end
      end

      # [reference, collection] for each reference of `expression`. `last`:
      # the rightmost operand so far; `listed`: followed by a comma.
      def supertype_references(expression, last, listed)
        case expression
        when Model::SupertypeExpressions::OneofSupertypeExpression
          operands = Array(expression.operands)
          operands.each_with_index.flat_map do |operand, i|
            supertype_references(operand, last && i == operands.length - 1, i < operands.length - 1)
          end
        when Model::SupertypeExpressions::BinarySupertypeExpression
          supertype_references(expression.operand1, false, false) +
            supertype_references(expression.operand2, last, false)
        when Model::References::SimpleReference
          collection = if listed then SUPERTYPE_LISTED
                       elsif last then SUPERTYPE_FINAL
                       else SUPERTYPE_OTHER
                       end
          [[expression, collection]]
        else []
        end
      end

      # Yields each child in any declared collection on the node (with the
      # collection attribute name), based on the type-driven
      # COLLECTION_REGISTRY. Returns nothing for nodes whose class is not
      # registered.
      def each_collection_on(node)
        attrs = Model::ModelElement.collection_registry[node.class]
        return unless attrs

        attrs.each do |attr|
          collection = node.public_send(attr)
          next unless collection.is_a?(Array)

          collection.each { |item| yield(item, attr) }
        end
      end
    end
  end
end
