# frozen_string_literal: true

module Expressir
  module Express
    # Handles attaching remarks (comments) to model elements after parsing.
    #
    # Two collaborators sit behind the `attach` interface:
    # - {ScopeResolver} answers "which scope contains line N?"
    # - {NodePositionIndex} answers "which model node is nearest line N?"
    #
    # Remark scanning itself lives in {RemarkScanner}; line→byte lookup lives
    # in {LineMap}. This class is the orchestrator: it walks the remarks, asks
    # the collaborators for targets, and writes the remarks onto the model.
    #
    # NOTE: Post-processing remark attachment has inherent limitations for scope-based
    # matching. Remarks with simple tags (like "WR1") inside scopes (TYPE, ENTITY, etc.)
    # cannot be perfectly matched without parsing context. This implementation prioritizes:
    # 1. Exact path matches (e.g., "schema.entity.WR1")
    # 2. Proximity-based matching for simple tags
    # 3. NOT creating spurious schema-level items for ambiguous tags
    class RemarkAttacher
      # Type-driven registries: maps each model class to its collection or
      # child attributes, resolved dynamically through ModelElement's
      # per-Ractor registry (never captured as a constant value, which
      # would be unshareable across Ractors); the COLLECTION_REGISTRY and
      # EXPRESSION_CHILDREN constants remain available via const_missing.
      def self.const_missing(name)
        case name
        when :COLLECTION_REGISTRY
          Model::ModelElement.collection_registry
        when :EXPRESSION_CHILDREN
          Model::ModelElement.child_attributes_registry
        else
          super
        end
      end

      # Collections holding executable statements — the regions a body
      # comment can belong to.
      STATEMENT_REGIONS = %i[
        statements else_statements action_statements otherwise_statements
      ].freeze

      # `WHERE <label> :` clause headers; the captured label maps to the
      # 1-based line number(s) it appears on.
      WHERE_CLAUSE_PATTERN = /\A\s*WHERE\s+(\w+)\s*:/i

      def initialize(source, annotations: false)
        @source = source
        @annotations = annotations
        @attached_spans = Set.new
        @line_map = LineMap.new(source.b)
        @model = nil
        @scope_resolver = nil
        @node_index = nil
        @owner_map = nil
        @active_scope_map = nil
        @code_lines = nil
      end

      def attach(model)
        @model = model
        remarks = RemarkScanner.new(@source, annotations: @annotations).scan

        @node_index = NodePositionIndex.new(model, @line_map)
        @scope_resolver = ScopeResolver.new(
          source: @source,
          model: model,
          nodes_with_positions: @node_index.nodes,
        )

        attach_tagged_remarks(remarks)
        attach_untagged_remarks(remarks)
        extend_source_slices(model)

        model
      ensure
        # Free expensive data structures once attachment is over. On the
        # raising path this also drops the memoized ownership map, which
        # would otherwise outlive the node index it was derived from.
        @source = nil
        @scope_resolver = nil
        @node_index = nil
        @line_map = nil
        @owner_map = nil
        @active_scope_map = nil
        @code_lines = nil
        @source_lines_for_where_clause = nil
        @where_clause_line_index = nil
        @supertype_operands = nil
        @code_without_remarks = nil
      end

      # Extend each node's captured slice through the remarks attached
      # to it (#712): the core lane's captures overshoot into the
      # trailing trivia — `source` there carries a declaration's
      # comments — while the ruby captures end at the last token. The
      # pass makes every lane's slice cover the same text. Idempotent:
      # the ends only grow. (A class-level entry point: parser.rb calls
      # it on the freshly attached model — it stays public.)
      def self.extend_source_slices(model, source)
        return unless model.is_a?(Model::ModelElement)
        return if source.nil? || source.empty?

        bytes = source.b
        index = NodePositionIndex.new(model, Expressir::Express::LineMap.new(bytes))
        index.nodes.each do |entry|
          node = entry[:node]
          next unless node.source_offset && node.source_length

          ends = [node.source_offset + node.source_length]
          Array(node.untagged_remarks).each do |remark|
            next unless remark.source_offset &&
              remark.source_offset > node.source_offset

            newline = bytes.index("\n", remark.source_offset)
            ends << (newline ? newline + 1 : bytes.length)
          end
          length = ends.max - node.source_offset
          node.source_length = length if length > node.source_length
          # `source` memoizes the node's formatted text at first read —
          # and the builder probes it before any remark is attached, so
          # every memoized copy is pre-attachment and stale (#712).
          # Drop any existing copy; the next read formats with the
          # remarks in. Only the memo is dropped: formatting the node
          # here to refresh its raw `source` attribute observed nothing
          # (the attribute is hydrate-only and its reader always formats)
          # and cost one subtree format per node.
          if node.instance_variable_defined?(:@formatted_source)
            node.remove_instance_variable(:@formatted_source)
          end
        end
      end

      private

      # The instance lane: same pass over the model just attached.
      def extend_source_slices(model)
        self.class.extend_source_slices(model, @source)
      end

      # ----- Tagged remark attachment -----

      def attach_tagged_remarks(remarks)
        tagged = remarks.select(&:tag)
        return if tagged.empty?

        tagged.each do |remark|
          next if @attached_spans.include?(remark.position)

          tag = remark.tag
          target = nil

          containing_scope = @scope_resolver.containing_scope_for(remark.line)

          # Check if this is an informal proposition tag (IP\d+)
          if tag.match?(/^IP\d+$/)
            scope = containing_scope || @scope_resolver.find_by_source_text(remark.line)
            if scope && supports_informal_propositions?(scope)
              target = create_or_find_informal_proposition(scope, tag)
            end
          end

          # Standard path-based lookup
          if target.nil?
            # Handle prefixed tags like wr:WR1, ip:IP1, ur:UR1
            if tag.include?(":") && !tag.include?(".")
              target = handle_prefixed_tag(tag, containing_scope, @model,
                                           get_schema_ids(@model))
            end

            # Strategy 1: Try exact path lookup
            if target.nil?
              target = find_by_exact_path(@model, tag)
            end

            # Strategy 1b: For paths with dots, try with scope path prefix first
            if target.nil? && tag.include?(".")
              if containing_scope && function_rule_procedure?(containing_scope)
                scope_path = build_scope_path(containing_scope)
                if scope_path
                  target = find_by_exact_path(@model, "#{scope_path}.#{tag}")
                end
              end

              if target.nil?
                schema_ids = get_schema_ids(@model)
                schema_ids.each do |schema_id|
                  target = find_by_exact_path(@model, "#{schema_id}.#{tag}")
                  break if target
                end
              end
            end

            # Strategy 2: For simple tags, find in containing scope first
            if target.nil? && !tag.include?(".")
              if containing_scope
                target = find_node_in_scope(containing_scope, tag)

                if target.nil? && supports_where_rules?(containing_scope)
                  target = find_target_in_where_clause(containing_scope, tag,
                                                       remark.line)
                end

                if target.nil? && !function_rule_procedure?(containing_scope)
                  schema_ids = get_schema_ids(@model)
                  schema_ids.each do |schema_id|
                    target = find_by_exact_path(@model, "#{schema_id}.#{tag}")
                    break if target
                  end
                end
              else
                schema_ids = get_schema_ids(@model)
                schema_ids.each do |schema_id|
                  target = find_by_exact_path(@model, "#{schema_id}.#{tag}")
                  break if target
                end
              end
            end

            # Strategy 3: Create implicit item for qualified paths only
            if target.nil? && tag.include?(".")
              # A tag whose first segment is a schema id is already
              # absolute: prepending the containing scope's path would
              # double-count it, and the implicit walk would then name
              # the item after the schema (#609 — `(*"s.f.lv"` inside f
              # must create `lv`, not `s`).
              absolute_tag = get_schema_ids(@model).include?(tag.split(".").first)
              if containing_scope && function_rule_procedure?(containing_scope) && !absolute_tag
                scope_path = build_scope_path(containing_scope)
                if scope_path
                  target = create_implicit_remark_item(@model, "#{scope_path}.#{tag}",
                                                       get_schema_ids(@model))
                end
              end
              if target.nil?
                target = create_implicit_remark_item(@model, tag,
                                                     get_schema_ids(@model))
              end
            end

            # Strategy 4: For simple tags at schema level, create implicit item
            if target.nil? && !tag.include?(".")
              schema_ids = get_schema_ids(@model)
              if schema_ids.any?
                target = create_implicit_remark_item_at_schema(@model, tag,
                                                               schema_ids.first)
              end
            end
          end

          if target
            # A shorthand tag resolved by path to the IP declaration itself
            # re-houses on its remark item (#705): the native lane stores
            # every `--IP1:` text there. (create_or_find returns the
            # existing DECLARATION, so the item is picked out explicitly.)
            if target.is_a?(Model::Declarations::InformalPropositionRule) &&
                remark.tag.to_s.match?(/^IP\d+$/)
              ip = create_or_find_informal_proposition(target.parent, remark.tag)
              if ip.is_a?(Model::Declarations::InformalPropositionRule)
                target = ip.remark_items&.find { |ri| ri.id == remark.tag } || ip
              end
            end
            add_tagged_remark(target, remark)
            @attached_spans << remark.position
          end
        end
      end

      # Stores a tagged remark. A `--IPn:` comment line of the source also
      # lists its text (empty for the bare marker) in `source_remarks` of the
      # proposition's remark item, so the plain form can write it while a text
      # that only a tagged description supplied is not written there.
      def add_tagged_remark(target, remark)
        add_remark(target, remark.text, format: remark.format, tag: remark.tag,
                                        source_offset: remark.position)
        return unless remark.format == Model::RemarkFormat::TAIL
        return unless target.is_a?(Model::Declarations::RemarkItem)
        return unless target.id == remark.tag && remark.tag.match?(/^IP\d+$/)

        target.source_remarks ||= []
        target.source_remarks << remark.text.to_s
      end

      # ----- Untagged remark attachment -----

      def attach_untagged_remarks(remarks)
        untagged = remarks.reject(&:tag)
        return unless untagged.any?

        untagged.each do |remark|
          next if @attached_spans.include?(remark.position)

          # What a remark says in its own text, such as `-- before
          # END_FUNCTION`, is not code: the END-line test reads the code of
          # the line (`code_lines`).
          line_content = code_lines[remark.line - 1].to_s
          if end_scope_line?(line_content)
            matched_node = @node_index.node_for_end_scope_at(remark.line, line_content) ||
              scope_owner_for_end_line(remark.line, line_content)
            if matched_node
              add_remark(matched_node, remark.text, format: remark.format, tag: nil,
                                                    source_offset: remark.position)
              @attached_spans << remark.position
              next
            end
          end

          target, placement, region = find_body_comment_target(remark)
          if target
            add_remark(target, remark.text, format: remark.format, tag: nil,
                                            placement: placement, region: region)
            @attached_spans << remark.position
            next
          end

          matched_node = @node_index.nearest_node_to(remark.line)
          if matched_node
            add_remark(matched_node, remark.text, format: remark.format, tag: nil,
                                                  source_offset: remark.position)
            @attached_spans << remark.position
          end
        end
      end

      def end_scope_line?(line_content)
        line_content =~ /END_(SCHEMA|ENTITY|TYPE|FUNCTION|PROCEDURE|RULE)/i
      end

      # A comment on an END_XXX line belongs to the scope that XXX closes.
      # Spans can miss on the grammar lane — source strings there are
      # reconstructions whose lengths undershoot the node's real extent,
      # so neither the end-window nor containment reaches the END line
      # (expressir#609 drift) — so this falls back to the scope walk: the
      # construct open at the START of the END line is the scope being
      # closed, by construction of the map.
      def scope_owner_for_end_line(line, line_content)
        type = case line_content
               when /END_SCHEMA/i then Model::Declarations::Schema
               when /END_ENTITY/i then Model::Declarations::Entity
               when /END_TYPE/i then Model::Declarations::Type
               when /END_FUNCTION/i then Model::Declarations::Function
               when /END_PROCEDURE/i then Model::Declarations::Procedure
               when /END_RULE/i then Model::Declarations::Rule
               end
        active = active_scope_map[line]
        return nil unless type.is_a?(Class) && active.is_a?(Array)

        klass, opener_line = active
        # ENTITY/TYPE openers are tracked as :other — the walk is
        # line-accurate, so trust it for those ends.
        return nil unless klass == type || (klass == :other && [Model::Declarations::Entity, Model::Declarations::Type].include?(type))

        @node_index.starting_at(opener_line)
          .find { |n| n[:node].is_a?(type) }&.dig(:node)
      end

      # Own-line body comments belong to the next statement in the same
      # statement region (Function body, THEN branch, ELSE branch, loop body):
      # attached there with LEADING placement. A comment with no following
      # statement in its region closes that region, so it attaches to the
      # region's owner with TRAILING placement and the region's name — an IF
      # owns two bodies that close at different keywords.
      #
      # Returns [nil, nil, nil] — "use the legacy fallback" — when the remark
      # shares a line with a node or sits outside any statement-bearing node.
      def find_body_comment_target(remark)
        line = remark.line
        # An own-line comment shares its line with no node. A node STARTING
        # here means the remark is an inline tail (code; -- note). The
        # end-line check is restricted to statements: container end_lines are
        # child-derived approximations that can collide with comment lines.
        label_block = where_label_block_target(remark)
        return label_block if label_block.first

        operand = supertype_operand_target(remark)
        return operand if operand.first

        if inline_remark?(remark)
          # The candidate pool carries both the nodes STARTING on the line
          # (the remark trails a statement's own text) and the nodes ENDING
          # on it (`END_IF; -- why` trails the statement that just closed —
          # #693). A node never both starts and ends past the remark, so the
          # two filters in inline_target stay disjoint.
          target, placement, region = inline_target(
            remark, @node_index.starting_at(line) + @node_index.ending_at(line)
          )
          return [target, placement, region] if target

          # A remark trailing a mid-construct keyword (`ELSE -- why`) starts
          # nothing and closes nothing; handled before the legacy fallthrough,
          # which would hand it to the enclosing construct unplaced — where
          # nothing renders it.
          mid = mid_keyword_inline_target(remark)
          # mid.first, not mid: the miss sentinel is the [nil, nil, nil]
          # array, which is truthy as a whole.
          return mid if mid.first

          # A remark on a LOCAL variable declaration line (`v : INTEGER; -- why`)
          # trails a declaration whose nodes carry no source spans; resolved
          # by the declared name (#693).
          variable = local_variable_target(remark)
          return variable if variable.first
        end

        # A closing keyword on the next code line is decisive: the comment
        # closes that body. Without this check the comment would instead be
        # read as leading the next statement of an OUTER region, which is
        # where it would wrongly render.
        clause = block_before_clause_target(remark)
        return clause if clause.first

        closing = closing_region_target(line, own_line: own_line_remark?(remark))
        return closing if closing.first

        # An own-line comment in the declaration part of a FUNCTION,
        # PROCEDURE or RULE leads the declaration written below it. The
        # statement lookup below would hand it to the first statement.
        head = head_declaration_target(remark)
        return head if head.first

        enclosing, region, = statement_region_for(line)
        if region
          following = region
            .select { |n| n[:line] > line }
            .min_by { |n| n[:position] }
          if following
            return [following[:node], Model::RemarkPlacement::LEADING,
                    before_case_label_region(following[:node], remark)]
          end

          # No following statement and no closing keyword above: the comment is
          # not demonstrably inside this body (it may sit after the whole
          # declaration). Keep the legacy attachment rather than guessing.
          return [enclosing[:node], nil, nil]
        end

        # A whole-line comment between declarations leads the next
        # declaration: the nearest semantic node starting after the
        # comment within the enclosing scope carries it with LEADING
        # placement (#696). Attributes carry no source spans, so a
        # comment inside an entity body finds nothing here and keeps
        # the legacy attachment.
        operand = supertype_operand_lead(remark)
        return operand if operand

        declaration = declaration_level_target(remark)
        return declaration if declaration.first

        schema_end_target(remark)
      end

      # A comment on a line of its own whose next code line is END_SCHEMA
      # closes the declarations of the schema that END_SCHEMA closes, the way
      # a comment before END_FUNCTION closes the statements. Blank lines and
      # further comments between the two are skipped; so is the rest of a
      # block comment, which may name END_SCHEMA in its text.
      def schema_end_target(remark)
        return [nil, nil, nil] unless line_content_for(remark.line).to_s.lstrip.start_with?("--", "(*")

        probe = remark.line
        while probe <= source_line_count
          content = line_content_for(probe).to_s.strip
          if content.start_with?("(*")
            probe += 1 until probe > source_line_count || line_content_for(probe).to_s.include?("*)")
          elsif !(content.empty? || content.start_with?("--"))
            break
          end
          probe += 1
        end
        return [nil, nil, nil] unless line_content_for(probe).to_s.strip.match?(/\AEND_SCHEMA\b/i)

        schema = @node_index.containing_node_of_type(Model::Declarations::Schema, probe)
        return [nil, nil, nil] unless schema

        [schema, Model::RemarkPlacement::TRAILING, "declarations"]
      end

      # A leading remark of the statement of a CASE action that was written
      # before the label of that action (between two actions, or before the
      # first) has the region BEFORE_LABEL: the formatter writes it above the
      # label. One written after the label has no region. The text between
      # the remark and the statement tells them apart: only remarks and
      # white space means the label is already behind the remark. (A label
      # that is a reference carries no source offset to compare.)
      def before_case_label_region(statement, remark)
        return unless statement.parent.is_a?(Model::Statements::CaseAction)
        return unless statement.source_offset

        gap = @source.b.byteslice(remark.position,
                                  statement.source_offset - remark.position)
        return if gap.nil? || only_remarks_and_space?(gap)

        Model::RemarkPlacement::BEFORE_LABEL_REGION
      end

      # Whether the bytes hold nothing but white space and remarks: a line
      # remark runs to the end of the line, a block remark to its matching
      # `*)` (they nest), and an unterminated block remark swallows the rest.
      def only_remarks_and_space?(gap)
        i = 0
        size = gap.bytesize
        while i < size
          byte = gap.getbyte(i)
          pair = gap.byteslice(i, 2)
          if [32, 9, 10, 12, 13].include?(byte)
            i += 1
          elsif pair == "--"
            i += 1 until i >= size || gap.getbyte(i) == 10
          elsif pair == "(*"
            depth = 1
            i += 2
            while i < size && depth.positive?
              case gap.byteslice(i, 2)
              when "(*" then depth += 1
                             i += 2
              when "*)" then depth -= 1
                             i += 2
              else i += 1
              end
            end
          else
            return false
          end
        end
        true
      end

      # A block comment at the start of a line, before the USE FROM or
      # REFERENCE FROM clause that begins on that line, leads the clause,
      # as an own-line comment above it does. The clause shares the line,
      # so it is neither "the next node after the line" nor outside the
      # scope the lookup measures; and a `--` comment at the end of the
      # line must not make the remark read as a trailing one.
      def block_before_clause_target(remark)
        content = line_content_for(remark.line).to_s
        return [nil, nil, nil] unless content.match?(CLAUSE_AFTER_BLOCKS)

        clause = @node_index.starting_at(remark.line).find do |n|
          n[:node].is_a?(Model::Declarations::Interface) &&
            n[:position] && n[:position] > remark.position
        end
        return [nil, nil, nil] unless clause

        [clause[:node], Model::RemarkPlacement::LEADING, nil]
      end

      CLAUSE_AFTER_BLOCKS = /\A(?:\s*\(\*.*?\*\))+\s*(?:USE|REFERENCE)\s+FROM\b/i

      # The nearest semantic node starting after the remark's line but
      # still inside the scope that contains the remark — the next
      # declaration the comment introduces.
      def declaration_level_target(remark)
        line = remark.line
        # An item of a SELECT list encloses nothing.
        scope = @node_index.spanning(line)
          .reject do |n|
            n[:node].is_a?(Model::ExpFile) ||
              n[:collection] == NodePositionIndex::SELECT_ITEMS
          end
          .min_by { |n| [n[:end_line] - n[:line], n[:line]] }
        limit = scope ? scope[:end_line] : line
        next_line = @node_index.next_start_after(line, limit)
        return [nil, nil, nil] unless next_line

        following = @node_index.starting_at(next_line).first
        # A remark between `SELECT` and the parenthesis, or after the code
        # of another line, does not lead an item of the list.
        if following[:collection] == NodePositionIndex::SELECT_ITEMS &&
            !leads_select_item?(remark)
          return [nil, nil, nil]
        end

        [following[:node], Model::RemarkPlacement::LEADING, nil]
      end

      # Whether the remark starts its line: nothing but blanks before it.
      def own_line_remark?(remark)
        line_content_for(remark.line).to_s.lstrip.start_with?("--", "(*")
      end

      # Whether the remark trails code on its own line. Decided from the
      # source text before it, not from node positions: container end lines
      # are child-derived approximations that collide with comment lines and
      # would misread an own-line comment as a trailing one.
      def inline_remark?(remark)
        content = line_content_for(remark.line).to_s
        opener = content.index("--")
        return false unless opener

        !content[0...opener].strip.empty?
      end

      # The columns (byte indexes in the line) of the `(* ... *)` comments
      # that follow the label of a WHERE rule on this line:
      # `wr1 : (* a *) (* b *) size > 0;`. The line starts with the label, so
      # no string comes before it; white space may separate the label's colon
      # and the comments; a comment nests and ends at its own `*)`. A comment
      # that does not end on the line is the last.
      def label_block_columns(content)
        match = content.b.match(/\A\s*[A-Za-z_]\w*\s*:(?!=)/n)
        return [] unless match

        bytes = content.b
        i = match.end(0)
        columns = []
        loop do
          i += 1 while bytes[i]&.match?(/\s/n)
          return columns unless bytes[i, 2] == "(*"

          columns << i
          depth = 0
          while i < bytes.bytesize
            case bytes[i, 2]
            when "(*" then depth += 1
                           i += 2
            when "*)" then depth -= 1
                           i += 2
                           break if depth.zero?
            else i += 1
            end
          end
          return columns unless depth.zero?
        end
      end

      # A `(* block *)` comment right after the label of a WHERE rule belongs
      # to that rule, written after the label like a `--` comment there.
      # Asked only on the first line of a WHERE rule.
      def where_label_block_target(remark)
        line = remark.line
        columns = label_block_columns(line_content_for(line).to_s)
        return [nil, nil, nil] unless columns.include?(remark.position - @line_map.line_start(line).to_i)

        rule = @node_index.starting_at(line)
          .find { |n| n[:node].is_a?(Model::Declarations::WhereRule) }
        return [nil, nil, nil] unless rule

        [rule[:node], Model::RemarkPlacement::INLINE,
         Model::RemarkPlacement::OPENER_REGION]
      end

      # A comment trailing code on its line belongs to the statement it
      # follows: `x := 1; -- why`, or the opener of a compound one, as in
      # `IF x THEN -- why`.
      #
      # Multi-line statements were once excluded here, because appending a
      # remark to one would carry it down to its closing keyword. They are
      # admitted now that the formatter can put an opener remark back on the
      # first line; the OPENER_REGION on the returned placement is what tells
      # it to, and without that region the old appending behaviour stands.
      def inline_target(remark, nodes)
        started_here = nodes.select do |n|
          takes_inline_remark?(n) &&
            n[:line] == remark.line &&
            n[:position] && n[:position] < remark.position
        end

        # Of the two that began here, whichever starts later is the one the
        # remark follows: `x := 0; IF n > 0 THEN -- why` trails the IF.
        began = [single_line_owner(started_here, remark.line),
                 opener_owner(started_here, remark.line)]
          .compact.max_by { |n| n[:position] }

        owner = began || closing_owner(nodes, remark)
        return [nil, nil, nil] unless owner

        [owner[:node], Model::RemarkPlacement::INLINE,
         opener_region(owner, remark.line)]
      end

      # Whether an indexed node takes a remark written after it on its
      # line: a TakesInlineRemark, or an item of a SELECT list. The item is
      # a reference, and a reference takes such a remark nowhere else (the
      # FOR items of a RULE are indexed too), so the index entry is asked,
      # not the class.
      def takes_inline_remark?(entry)
        entry[:node].is_a?(Model::TakesInlineRemark) ||
          entry[:collection] == NodePositionIndex::SELECT_ITEMS
      end

      # Whether the remark stands where it can lead an item of a SELECT
      # list: the code before it, on its line or on the lines above, ends
      # with the parenthesis that opens the list or with the comma of the
      # item before, and no code follows it on its line.
      def leads_select_item?(remark)
        code = keyword_scannable(line_content_for(remark.line).to_s)
        before, _, block = code.partition("(*")
        return false unless block.partition("*)").last.strip.empty?

        before = last_code_before(remark.line) if before.strip.empty?
        before.rstrip.end_with?("(", ",")
      end

      # The code of the nearest line above `line` that holds code.
      def last_code_before(line)
        (line - 1).downto(1) do |number|
          code = keyword_scannable(line_content_for(number).to_s)
            .gsub(/\(\*.*?\*\)/, "").strip
          return code unless code.empty? || code.start_with?("(*")
        end
        ""
      end

      # A node beginning and ending on the remark's line. Ranked by where it
      # ends, so of several sharing the line the outermost complete one wins:
      # `CASE n OF 1 : x := 2; END_CASE; -- why` trails the CASE, not its
      # action.
      def single_line_owner(candidates, line)
        candidates
          .select { |n| n[:end_line] == line }
          .max_by { |n| n[:position] + NodePositionIndex.span_length(n[:node]) }
      end

      # A node whose opener is on the remark's line but which continues past
      # it. Ranked by where it STARTS, not where it ends: such a node's source
      # spans its whole body, so ranking by end would let an enclosing block
      # outrank the one the remark actually follows.
      def opener_owner(candidates, line)
        candidates
          .select { |n| n[:end_line] && n[:end_line] > line }
          .max_by { |n| n[:position] }
      end

      # Nothing began on the remark's line, so it may still be closing one
      # that began earlier:
      #
      #     REFERENCE FROM x
      #       (a, b); -- why
      #
      # Only reached as a fallback. Were it folded into the main lookup, an
      # enclosing block would become a candidate for every remark inside it,
      # since a node's end line is derived from its children.
      def closing_owner(nodes, remark)
        nodes
          .select do |n|
            takes_inline_remark?(n) &&
              n[:end_line] == remark.line && n[:line] &&
              n[:line] < remark.line &&
              n[:position] && n[:position] < remark.position
          end
          .max_by { |n| n[:position] }
      end

      # A remark trailing a node that closes on its line follows the whole
      # node, so it is written back the way an ordinary inline remark is. One
      # that continues past the line trailed the node's opener instead, and
      # belongs back there rather than after the closing keyword.
      def opener_region(owner, line)
        return nil unless owner[:end_line] && owner[:end_line] > line

        # `USE FROM x ( -- why`: the remark follows the parenthesis that
        # opens the item list, and belongs back after it.
        if owner[:node].is_a?(Model::Declarations::Interface) && opens_item_list?(line)
          return Model::RemarkPlacement::ITEMS_REGION
        end

        Model::RemarkPlacement::OPENER_REGION
      end

      # Whether the line, up to its `--` remark, ends with an opening
      # parenthesis. A line that holds a `(* *)` remark as well is left out:
      # the region is one per line, and that remark may stand on the other
      # side of the parenthesis.
      def opens_item_list?(line)
        code = keyword_scannable(line_content_for(line).to_s)
        code.rstrip.end_with?("(") && !code.include?("(*")
      end

      # Lines beginning with a mid-construct keyword. The keyword closes
      # nothing and opens nothing, but the remark trailing it belongs to the
      # construct it branches — written back after the keyword, not after the
      # construct's END_. A bare case label (`1 :` with the action on the
      # next line) is the same shape: the remark belongs back on the label
      # line (#693).
      MID_KEYWORD_REGIONS = {
        /\AELSE\b/i => [Model::Statements::If,
                        Model::RemarkPlacement::ELSE_REGION],
        /\AOTHERWISE\b/i => [Model::Statements::Case,
                             Model::RemarkPlacement::OTHERWISE_REGION],
        /\A(?:\d+|[A-Za-z_]\w*)\s*:\s*\z/i => [Model::Statements::Case,
                                               Model::RemarkPlacement::LABEL_REGION],
      }.freeze

      # A remark (a line or a block comment) after an operand of a
      # SUBTYPE_CONSTRAINT's supertype expression, on the line the operand
      # ends on: inline on the nearest operand that ends before it, when
      # nothing but what the formatter writes after that operand stands
      # between them. That is the comma of an operand of a ONEOF list, or,
      # for the last operand of the whole expression, the parentheses and
      # the `;` that end it.
      def supertype_operand_target(remark)
        operand = supertype_operands.select { |n| n[:finish] <= remark.position }.max_by { |n| n[:finish] }
        return [nil, nil, nil] unless operand && operand[:finish] >= line_start_of(remark.position)

        finish = operand[:finish]
        between = @source.byteslice(finish, remark.position - finish).to_s.gsub(/\s/, "")
        allowed = case operand[:collection]
                  when NodePositionIndex::SUPERTYPE_LISTED then between.match?(/\A\)*,\z/)
                  when NodePositionIndex::SUPERTYPE_FINAL then between.match?(/\A\)*;?\z/)
                  else false
                  end
        allowed ? [operand[:node], Model::RemarkPlacement::INLINE, nil] : [nil, nil, nil]
      end

      # A remark with no code after it on its line, when the next code
      # starts with an operand of a SUBTYPE_CONSTRAINT's supertype
      # expression: it leads that operand if the last code before the remark
      # is a comma or the `(` that opens a ONEOF list, and nothing but white
      # space and comments lies between the remark and the operand's name.
      # A comment that stands inside the own parentheses of an operand is
      # not taken. Nil when the next code is not such an operand.
      def supertype_operand_lead(remark)
        following = supertype_operands.select { |n| n[:position] >= remark.position }.min_by { |n| n[:position] }
        # Only white space and a new line lie between the remark and the
        # operand. The span of an operand in parentheses starts at its `(`,
        # that of the Rust parser at its name, so a `(` before the name is
        # found in both ways.
        gap = following && code_without_remarks.byteslice(remark.position, following[:position] - remark.position)
        blank_gap = gap&.include?("\n") && gap.match?(/\A[ \t\r\n\f]*\z/)
        unless blank_gap && code_without_remarks.getbyte(following[:position]) != 40
          # Other code first: when the next node to start is an operand all
          # the same, the remark is not the declaration's to lead.
          next_line = @node_index.next_start_after(remark.line, source_line_count)
          next_entry = next_line && @node_index.starting_at(next_line).first
          return next_entry && NodePositionIndex::SUPERTYPE_OPERANDS.include?(next_entry[:collection]) ? [nil, nil, nil] : nil
        end

        # The last code before the remark: a comma, or the `(` of a ONEOF.
        last = remark.position.positive? && code_without_remarks.rindex(/[^ \t\r\n\f]/, remark.position - 1)
        listed = last && (code_without_remarks.getbyte(last) == 44 ||
          (code_without_remarks.getbyte(last) == 40 && oneof_before?(last)))
        return [nil, nil, nil] unless listed && following[:collection] != NodePositionIndex::SUPERTYPE_OTHER

        [following[:node], Model::RemarkPlacement::LEADING, nil]
      end

      # Whether the word before the `(` at `index` is ONEOF.
      def oneof_before?(index)
        word_end = code_without_remarks.rindex(/[^ \t\r\n\f]/, index - 1)
        return false unless word_end && word_end >= 4

        code_without_remarks.byteslice(word_end - 4, 5).casecmp?("oneof") &&
          (word_end == 4 || code_without_remarks.byteslice(word_end - 5, 1).match?(/\W/))
      end

      # The source with every comment overwritten by spaces (new lines
      # kept), as bytes, so that its positions are the source's.
      def code_without_remarks
        @code_without_remarks ||= @source.b.gsub(/'[^']*'|\(\*.*?\*\)|--[^\n]*/m) do |text|
          text.start_with?("'") ? text : text.gsub(/[^\n]/n, " ")
        end
      end

      # The byte position where the line of `position` starts.
      def line_start_of(position)
        (code_without_remarks.rindex("\n", position - 1) || -1) + 1
      end

      # The references of every supertype expression, each with where its
      # name ends: the own closing parentheses of an operand, and the white
      # space and comments before them, are not part of it, so that the
      # span of an operand in parentheses as the Ruby builders give it and
      # the span of the Rust parser (the name) are read alike.
      def supertype_operands
        @supertype_operands ||= @node_index.nodes.filter_map do |n|
          next unless NodePositionIndex::SUPERTYPE_OPERANDS.include?(n[:collection]) && n[:position]

          span_end = n[:position] + NodePositionIndex.span_length(n[:node])
          n.merge(finish: code_without_remarks.rindex(/[^\s)]/, span_end - 1) + 1)
        end
      end

      # Attach `ELSE -- why` / `OTHERWISE : -- why` to the innermost
      # enclosing IF / CASE with INLINE placement and the keyword's region.
      # Returns [nil, nil, nil] when the line head is no mid-construct
      # keyword or no construct of the right kind spans the line.
      def mid_keyword_inline_target(remark)
        content = line_content_for(remark.line).to_s
        opener = content.index("--")
        return [nil, nil, nil] unless opener

        owner = MID_KEYWORD_REGIONS.find { |pattern, _| content[0...opener].strip.match?(pattern) }
        return [nil, nil, nil] unless owner

        klass, region = owner[1]
        innermost = @node_index.nodes.select do |n|
          n[:node].is_a?(klass) && n[:line] && n[:end_line] &&
            n[:line] < remark.line && n[:end_line] > remark.line
        end.max_by { |n| n[:line] }
        return [nil, nil, nil] unless innermost

        [innermost[:node], Model::RemarkPlacement::INLINE, region]
      end

      # The nested declarations of a callable: its own collections, before
      # LOCAL and the statements.
      HEAD_COLLECTIONS = %i[
        types entities subtype_constraints functions procedures constants
      ].freeze

      # A comment on its own line in the declaration part of a FUNCTION,
      # PROCEDURE or RULE. Before a nested declaration it leads that
      # declaration; before LOCAL or END_LOCAL it closes the part above
      # (TRAILING, region declarations or variables); before a LOCAL
      # variable it leads the variable. The variables carry no source spans,
      # so the next code line names the one (as in local_variable_target).
      # Nothing else follows the declaration part but the statements and
      # WHERE rules, so a body that starts above the line found means the
      # comment is not in the declaration part. Only `--` comments and
      # one-line `(* *)` comments take part: a comment of several lines is
      # left to the lookups that follow.
      def head_declaration_target(remark)
        line = remark.line
        return [nil, nil, nil] unless only_remark?(line_content_for(line))

        callable = innermost_candidate(@node_index.spanning(line).select do |n|
          n[:line] < line && function_rule_procedure?(n[:node])
        end)
        return [nil, nil, nil] unless callable

        owner = callable[:node]
        body = @node_index.children_in(owner, STATEMENT_REGIONS + [:where_rules])
          .select { |n| n[:line] > line }.map { |n| n[:line] }.min
        in_head = ->(l) { body.nil? || l < body }

        nested = @node_index.children_in(owner, HEAD_COLLECTIONS)
          .select { |n| n[:line] > line }.min_by { |n| n[:position] }
        if nested
          return [nested[:node], Model::RemarkPlacement::LEADING, nil] if in_head.(nested[:line])

          return [nil, nil, nil]
        end

        code_line = next_code_line(line)
        return [nil, nil, nil] unless code_line && in_head.(code_line[0]) && owner.variables&.any?

        if code_line[1].match?(/\ALOCAL\b/i)
          return [owner, Model::RemarkPlacement::TRAILING, "declarations"]
        elsif code_line[1].match?(/\AEND_LOCAL\b/i)
          return [owner, Model::RemarkPlacement::TRAILING, "variables"]
        end

        # A variable is led only from inside the LOCAL block of this
        # callable, after the end of a declaration: a comment between the
        # names of one declaration, or in a statement body, is not.
        text = (callable[:line]...line).map { |n| line_content_for(n) }.join("\n").b
        inside, last = local_block_state(text)
        return [nil, nil, nil] unless inside && (last == ";" || last.casecmp?("LOCAL"))

        names = code_line[1][/\A\s*([A-Za-z_]\w*(?:\s*,\s*[A-Za-z_]\w*)*)\s*:(?!=)/, 1]&.split(/\s*,\s*/)
        variable = names && owner.variables.find do |v|
          names.any? { |name| name.casecmp?(v.id) }
        end
        return [nil, nil, nil] unless variable

        [variable, Model::RemarkPlacement::LEADING, nil]
      end

      # Whether a source line holds nothing but remarks: `--` comments and
      # one-line `(* *)` blocks, which nest. A block left open at the end of
      # the line, or code, makes it false.
      def only_remark?(content)
        i = 0
        depth = 0
        while i < content.length
          pair = content[i, 2]
          if depth.zero? && pair == "--"
            return true
          elsif pair == "(*"
            depth += 1
            i += 2
          elsif depth.positive? && pair == "*)"
            depth -= 1
            i += 2
          elsif depth.zero? && !content[i].match?(/\s/)
            return false
          else
            i += 1
          end
        end
        depth.zero?
      end

      # The first line after `line` that holds code, as [line number, text]:
      # blank lines and lines of remarks only are skipped.
      def next_code_line(line)
        probe = line + 1
        while probe <= source_line_count
          content = line_content_for(probe).to_s.strip
          return [probe, content] unless content.empty? || only_remark?(content)

          probe += 1
        end
        nil
      end

      # Whether the end of `text` stands inside the LOCAL block of the
      # callable that `text` starts, and the last code token before it:
      # [inside, token]. Remarks and string literals are skipped; LOCAL opens
      # the block and END_LOCAL closes it.
      def local_block_state(text)
        inside = false
        last = ""
        i = 0
        while i < text.bytesize
          pair = text.byteslice(i, 2)
          char = text.byteslice(i, 1)
          if pair == "--"
            i += 1 while i < text.bytesize && text.getbyte(i) != 10
          elsif pair == "(*"
            depth = 0
            while i < text.bytesize
              pair = text.byteslice(i, 2)
              depth += 1 if pair == "(*"
              depth -= 1 if pair == "*)"
              i += ["(*", "*)"].include?(pair) ? 2 : 1
              break if depth.zero?
            end
          elsif ["'", '"'].include?(char)
            i += 1
            i += (text.byteslice(i, 2) == "''" ? 2 : 1) until i >= text.bytesize || (text.byteslice(i, 1) == char && text.byteslice(i, 2) != "''")
            i += 1
            last = "'"
          elsif char.match?(/[A-Za-z_]/n)
            word = text.match(/\G\w+/n, i)[0]
            last = word
            inside = true if word.casecmp?("LOCAL")
            inside = false if word.casecmp?("END_LOCAL")
            i += word.bytesize
          elsif char.match?(/\s/n)
            i += 1
          else
            last = char
            i += 1
          end
        end
        [inside, last]
      end

      # A remark on a LOCAL variable declaration line — `v : INTEGER; -- why`.
      # Local variables carry no source spans, so the line's declared name is
      # matched against the enclosing scope's variables (#693). A multi-name
      # line (`a, b : INTEGER;`) matches any of its names.
      def local_variable_target(remark)
        content = line_content_for(remark.line).to_s
        opener = content.index("--")
        return [nil, nil, nil] unless opener

        names = content[0...opener].scan(/[A-Za-z_]\w*\s*(?=,|\s*:)/)
          .map(&:strip)
        return [nil, nil, nil] if names.empty?

        scope = @node_index.nodes.select do |n|
          (n[:node].is_a?(Model::Declarations::Function) ||
            n[:node].is_a?(Model::Declarations::Procedure) ||
            n[:node].is_a?(Model::Declarations::Entity)) &&
            n[:line] && n[:end_line] &&
            n[:line] < remark.line && n[:end_line] > remark.line
        end.min_by { |n| n[:end_line] - n[:line] }
        return [nil, nil, nil] unless scope

        owner = scope[:node]
        # Callable locals and entity attributes (explicit, derived,
        # inverse) carry no source spans; the declared name is what a
        # trailing remark can be resolved by (#693, #696).
        named_children = lambda do |node|
          if node.respond_to?(:variables)
            Array(node.variables)
          elsif node.is_a?(Model::Declarations::Entity)
            Array(node.attributes) + Array(node.derived_attributes) +
              Array(node.inverse_attributes)
          else
            []
          end
        end
        variable = named_children.(owner).find do |v|
          names.include?(v.id)
        end
        return [nil, nil, nil] unless variable

        [variable, Model::RemarkPlacement::INLINE, nil]
      end

      # Which closing keyword ends which region of which owner. A comment
      # sitting between a body's last statement and one of these keywords
      # closes that body.
      CLOSING_KEYWORDS = {
        /\AELSE\b/i => [Model::Statements::If, :statements],
        /\AEND_IF\b/i => [Model::Statements::If, :else_statements],
        /\AOTHERWISE\b/i => [Model::Statements::Case, :action_statements],
        /\AEND_CASE\b/i => [Model::Statements::Case, :otherwise_statements],
        /\AEND_REPEAT\b/i => [Model::Statements::Repeat, :statements],
        /\AEND_ALIAS\b/i => [Model::Statements::Alias, :statements],
        /\AEND\s*;/i => [Model::Statements::Compound, :statements],
        # A RULE's executable body ends at WHERE, not at END_RULE.
        /\AWHERE\b/i => [Model::Declarations::Rule, :statements],
        /\AEND_FUNCTION\b/i => [Model::Declarations::Function, :statements],
        /\AEND_PROCEDURE\b/i => [Model::Declarations::Procedure, :statements],
        # END_RULE closes the WHERE section when the rule has one.
        /\AEND_RULE\b/i => [Model::Declarations::Rule, :where_rules],
        # So do END_ENTITY and END_TYPE.
        /\AEND_ENTITY\b/i => [Model::Declarations::Entity, :where_rules],
        /\AEND_TYPE\b/i => [Model::Declarations::Type, :where_rules],
        # DERIVE, INVERSE and UNIQUE close the section before them. So does
        # the WHERE of an ENTITY or a TYPE, resolved in closing_region_target
        # from the construct open at that line (the entry above is a RULE's).
        /\ADERIVE\b/i => [Model::Declarations::Entity, :attributes],
        /\AINVERSE\b/i => [Model::Declarations::Entity, :derived_attributes],
        /\AUNIQUE\b/i => [Model::Declarations::Entity, :inverse_attributes],
      }.freeze

      # Declarations whose bodies hold no statements. Only a comment on a
      # line of its own closes one of these: a comment at the end of a code
      # line belongs to the attribute, rule or item written on that line.
      DECLARATION_BODY_OWNERS = [
        Model::Declarations::Entity, Model::Declarations::Type
      ].freeze

      # Whether an entity has attributes of that kind, wherever the model
      # keeps them: the Ruby builders put every kind in `attributes`.
      ENTITY_HAS_KIND = lambda do |entity, kind|
        [entity.attributes, entity.derived_attributes, entity.inverse_attributes]
          .flat_map { |items| Array(items).flatten }
          .any? { |attribute| attribute.respond_to?(:kind) && attribute.kind == kind }
      end

      # Regions whose owner may not have that body, in which case the
      # keyword closes the earlier region instead.
      REGION_FALLBACKS = {
        [Model::Statements::If, :else_statements] =>
          [:statements, ->(n) { n.else_statements&.length&.positive? }],
        [Model::Statements::Case, :otherwise_statements] =>
          [:action_statements, ->(n) { !n.otherwise_statement.nil? }],
        [Model::Declarations::Rule, :where_rules] =>
          [:statements, ->(n) { n.where_rules&.length&.positive? }],
        # END_ENTITY and the section keywords close the last section the
        # entity has before them, END_TYPE the definition when the type
        # has no WHERE section.
        [Model::Declarations::Entity, :where_rules] =>
          [:unique_rules, ->(n) { n.where_rules&.length&.positive? }],
        [Model::Declarations::Entity, :unique_rules] =>
          [:inverse_attributes, ->(n) { n.unique_rules&.length&.positive? }],
        [Model::Declarations::Entity, :inverse_attributes] =>
          [:derived_attributes, ->(n) { ENTITY_HAS_KIND.call(n, Model::Declarations::Attribute::INVERSE) }],
        [Model::Declarations::Entity, :derived_attributes] =>
          [:attributes, ->(n) { ENTITY_HAS_KIND.call(n, Model::Declarations::Attribute::DERIVED) }],
        [Model::Declarations::Type, :where_rules] =>
          [:underlying_type, ->(n) { n.where_rules&.length&.positive? }],
      }.freeze

      # A node's indexed span stops at its last child, so a comment written
      # after that child but before the node's closing keyword sits outside
      # every span and never reaches statement_region_for. Resolve it from
      # the keyword that follows: it names both the owner type and the body
      # being closed.
      def closing_region_target(line, own_line: true)
        keyword_owner, region, keyword_line = closing_keyword_after(line)
        return [nil, nil, nil] unless keyword_owner

        keyword_owner, region = declaration_where(keyword_owner, region, keyword_line)
        return [nil, nil, nil] if !own_line && DECLARATION_BODY_OWNERS.include?(keyword_owner)

        # The owner is the construct the keyword actually closes — the
        # innermost one still open at that line. Picking the latest node of
        # the right class instead would grab an already-closed inner block
        # (nested IFs) or an unrelated earlier declaration (a RULE, when the
        # WHERE really belongs to an ENTITY).
        opener_line = active_opener_line(keyword_line, keyword_owner)
        return [nil, nil, nil] unless opener_line

        # Several constructs of the class may start on that line: the one
        # still open reaches the keyword line.
        starting = @node_index.starting_at(opener_line).select { |n| n[:node].is_a?(keyword_owner) }
        owner = starting.reverse.find { |n| n[:end_line] && n[:end_line] >= keyword_line } || starting.first
        return [nil, nil, nil] unless owner

        # END_IF closes the THEN body when there is no ELSE; END_CASE closes
        # the last action when there is no OTHERWISE.
        loop do
          fallback, present = REGION_FALLBACKS[[keyword_owner, region]]
          break if fallback.nil? || present.call(owner[:node])

          region = fallback
        end

        [owner[:node], Model::RemarkPlacement::TRAILING, region.to_s]
      end

      # The WHERE keyword of a RULE closes its statements. Where an ENTITY or a
      # TYPE is open at that line it closes the unique rules (or the section
      # before them) or the definition.
      def declaration_where(owner, region, keyword_line)
        return [owner, region] unless owner == Model::Declarations::Rule && region == :statements

        klass, opener_line = active_scope_map[keyword_line]
        return [owner, region] unless klass == :other

        declaration = @node_index.starting_at(opener_line).map { |n| n[:node] }
          .find { |n| DECLARATION_BODY_OWNERS.any? { |c| n.is_a?(c) } }
        case declaration
        when Model::Declarations::Entity then [Model::Declarations::Entity, :unique_rules]
        when Model::Declarations::Type then [Model::Declarations::Type, :underlying_type]
        else [owner, region]
        end
      end

      # The first non-blank, non-comment source line after `line`.
      # Source keywords that open a nestable construct, paired with the class
      # of node they produce. Used to find which construct a closing keyword
      # actually belongs to.
      OPENERS = [
        [/\bIF\b/i, Model::Statements::If],
        [/\bCASE\b.*?\bOF\b/i, Model::Statements::Case],
        [/\bREPEAT\b/i, Model::Statements::Repeat],
        [/\bALIAS\b/i, Model::Statements::Alias],
        [/\bBEGIN\b/i, Model::Statements::Compound],
        [/\A\s*FUNCTION\b/i, Model::Declarations::Function],
        [/\A\s*PROCEDURE\b/i, Model::Declarations::Procedure],
        [/\A\s*RULE\b/i, Model::Declarations::Rule],
        [/\A\s*ENTITY\b/i, :other],
        [/\A\s*TYPE\b/i, :other],
      ].freeze

      CLOSERS = /\bEND_IF\b|\bEND_CASE\b|\bEND_REPEAT\b|\bEND_ALIAS\b|\bEND_FUNCTION\b|\bEND_PROCEDURE\b|\bEND_RULE\b|\bEND_ENTITY\b|\bEND_TYPE\b|\bEND\s*;/i

      # Strips what must not be scanned for keywords: string literals and a
      # trailing `--` remark. Without this, `x := 'IF a THEN'` or a comment
      # mentioning REPEAT would push a construct that never opened.
      def keyword_scannable(content)
        without_strings = content.gsub(/'[^']*'/, "''")
        tail = without_strings.index("--")
        tail ? without_strings[0...tail] : without_strings
      end

      # The opening line of the innermost construct still open at
      # `keyword_line`, or nil when that construct is not of `expected_class`.
      def active_opener_line(keyword_line, expected_class)
        active = active_scope_map[keyword_line]
        return nil unless active

        # ENTITY / TYPE openers are tracked as :other; the class check on
        # the node found at the opener line tells the two apart.
        klass, opener_line = active
        untracked = klass == :other && DECLARATION_BODY_OWNERS.include?(expected_class)
        return nil unless klass == expected_class || untracked

        opener_line
      end

      # Line number => the construct open at the START of that line, as
      # [class, opening_line]. Built once per source: rescanning from line 1
      # for every trailing comment is quadratic, and on a comment-dense file
      # that cost dominates parsing entirely.
      def active_scope_map
        @active_scope_map ||= build_active_scope_map
      end

      def build_active_scope_map
        map = {}
        stack = []
        (1..source_line_count).each do |ln|
          map[ln] = stack.last
          content = code_lines[ln - 1].to_s.strip
          next if content.empty?

          line_events(content).each do |_offset, kind, klass|
            kind == :open ? stack << [klass, ln] : stack.pop
          end
        end
        map
      end

      # The code of each source line, for the scope map only: strings
      # blanked, a `--` tail cut and every part inside a `(* ... *)` comment
      # removed. The comment state runs from line to line, so a remark of
      # several lines, or one that nests, hides the keywords written in its
      # prose; a `--` inside a block remark ends nothing, and a `(*` inside a
      # string or after `--` opens nothing.
      def code_lines
        @code_lines ||= scan_code_lines
      end

      def scan_code_lines
        depth = 0
        source_lines_for_where_clause.map do |raw|
          chars = raw.chars
          code = +""
          i = 0
          while i < chars.length
            pair = chars[i, 2].join
            if depth.positive?
              if pair == "(*"
                depth += 1
                i += 2
              elsif pair == "*)"
                depth -= 1
                code << " " if depth.zero?
                i += 2
              else
                i += 1
              end
            elsif chars[i] == "'"
              close = chars[(i + 1)..].index("'")
              code << "''"
              i = close ? i + close + 2 : chars.length
            elsif pair == "--"
              break
            elsif pair == "(*"
              depth = 1
              i += 2
            else
              code << chars[i]
              i += 1
            end
          end
          code
        end
      end

      # Opener/closer events on one line, ordered by where they appear.
      # EVERY occurrence is collected, not just the first: a line holding two
      # complete IF blocks contributes two openers and two closers, and
      # recording only one opener would over-pop the enclosing construct.
      def line_events(content)
        events = []
        OPENERS.each do |pattern, klass|
          content.enum_for(:scan, pattern).each do
            events << [Regexp.last_match.begin(0), :open, klass]
          end
        end
        content.enum_for(:scan, CLOSERS).each do
          events << [Regexp.last_match.begin(0), :close, nil]
        end
        events.sort_by(&:first)
      end

      # The first code line after the remark that starts on `line`, matched
      # against CLOSING_KEYWORDS. The scan starts after the LAST line of that
      # remark (a `(* ... *)` comment may span several lines and may nest),
      # then skips whole block comments, `--` lines and blank lines.
      def closing_keyword_after(line)
        last, after = comment_end(line)
        # Code after the `*)` on the last line of a comment of several
        # lines: the comment is not on lines of its own before a keyword.
        return [nil, nil, nil] if last > line && code_follows?(line_content_for(last).to_s[after..].to_s)

        probe = last + 1
        # Skip further comment lines AND blank lines: a comment separated
        # from its closing keyword by an empty line still closes that body.
        while probe <= source_line_count
          content = line_content_for(probe).to_s.strip
          # Embedded remark blocks (`(*"tag" ... *)`) that the renderer
          # emits between a trailing comment and the closing keyword:
          # skip the whole block, the keyword lies beyond it (#609).
          if content.start_with?("(*")
            ending, after = comment_end(probe)
            # After a remark of several lines, code after that block on its
            # last line is the next code: no closing keyword at the start of
            # a line. (A remark of one line is read as before.)
            return [nil, nil, nil] if last > line && code_follows?(line_content_for(ending).to_s[after..].to_s)

            probe = ending + 1
            next
          end
          break unless content.empty? || content.start_with?("--")

          probe += 1
        end
        content = line_content_for(probe).to_s.strip
        CLOSING_KEYWORDS.each do |pattern, owner_region|
          return [*owner_region, probe] if content.match?(pattern)
        end
        [nil, nil, nil]
      end

      # Where the comment starting on `line` ends: the line (`line` itself
      # for a `--` comment or a block closed on its line, else the line of the
      # `*)` that closes the outermost `(*`; blocks nest) and the offset in
      # that line just after the comment.
      def comment_end(line)
        depth = 0
        probe = line
        while probe <= source_line_count
          text = line_content_for(probe).to_s
          i = probe == line ? comment_start_index(text) : 0
          return [probe, text.length] if i.nil? || (depth.zero? && text[i, 2] == "--")

          while i < text.length
            pair = text[i, 2]
            if pair == "(*"
              depth += 1
              i += 2
            elsif pair == "*)" && depth.positive?
              depth -= 1
              i += 2
              return [probe, i] if depth.zero?
            else
              i += 1
            end
          end
          probe += 1
        end
        [source_line_count, line_content_for(source_line_count).to_s.length]
      end

      # Whether `rest`, the text after a comment on its line, holds code:
      # further `(* ... *)` comments closed on the line are passed over; a
      # comment left open, a `--` comment and white space are not code.
      def code_follows?(rest)
        i = 0
        loop do
          i += 1 while i < rest.length && rest[i].match?(/[ \t\r\n\f]/)
          return i < rest.length && rest[i, 2] != "--" unless rest[i, 2] == "(*"

          depth = 0
          while i < rest.length
            pair = rest[i, 2]
            if pair == "(*"
              depth += 1
              i += 2
            elsif pair == "*)"
              depth -= 1
              i += 2
              break if depth.zero?
            else
              i += 1
            end
          end
          return false if depth.positive?
        end
      end

      # Where the first comment of a source line starts, skipping the quoted
      # strings before it; nil when the line holds none.
      def comment_start_index(text)
        quoted = false
        text.length.times do |i|
          quoted = !quoted if text[i] == "'"
          return i if !quoted && ["(*", "--"].include?(text[i, 2])
        end
        nil
      end

      def statement_region_for(line, nodes = nil)
        candidates = (nodes || @node_index.spanning(line)).select do |n|
          n[:line] && n[:end_line] && n[:line] <= line && n[:end_line] >= line &&
            (n[:node].is_a?(Model::Statement) || function_rule_procedure?(n[:node]))
        end
        enclosing = innermost_candidate(candidates)
        return [nil, nil, nil] unless enclosing

        children = @node_index.children_in(enclosing[:node], STATEMENT_REGIONS)
        return [enclosing, nil, nil] if children.empty?

        preceding = children.select { |n| n[:line] < line }.max_by { |n| n[:position] }
        following = children.select { |n| n[:line] > line }.min_by { |n| n[:position] }
        region_attr = region_attr_for(line, preceding, following)
        return [enclosing, nil, nil] unless region_attr

        [enclosing, children.select { |n| n[:collection] == region_attr }, region_attr]
      end

      # Node end lines are child-derived approximations, so a parent's span
      # can come out SMALLER than a child's and span size alone picks the
      # wrong container. Ownership links are exact: drop every candidate
      # that is an ancestor of another candidate, then pick the smallest
      # span among the true leaves.
      def innermost_candidate(candidates)
        return candidates.first if candidates.length <= 1

        owner_of = owner_map
        ancestors = Set.new.compare_by_identity
        candidates.each do |cand|
          current = owner_of[cand[:node]]
          while current
            ancestors << current
            current = owner_of[current]
          end
        end

        leaves = candidates.reject { |n| ancestors.include?(n[:node]) }
        (leaves.empty? ? candidates : leaves).min_by { |n| n[:end_line] - n[:line] }
      end

      # The node index is immutable during attachment, so its ownership map
      # only needs to be built once for all body remarks.
      def owner_map
        # Identity comparison must be enabled BEFORE the hash is populated.
        # Model elements compare by value, so two distinct-but-equal nodes
        # would collapse into one entry during a plain build, and switching
        # to identity afterwards cannot recover the lost entry.
        @owner_map ||= @node_index.nodes.each_with_object(
          {}.compare_by_identity,
        ) { |n, map| map[n[:node]] = n[:owner] }
      end

      # The keyword that opens each region, for regions that follow another
      # region of the same owner. A comment in the gap belongs to whichever
      # side of this keyword it was written on.
      REGION_OPENERS = {
        else_statements: /\A(?:.*;)?\s*ELSE(?:\s*--.*)?\z/i,
        otherwise_statements: /\A\s*OTHERWISE\b/i,
      }.freeze

      # A comment between two regions of the same owner — between the THEN
      # body and ELSE, or between the last CASE action and OTHERWISE — sits
      # on one side of the keyword that opens the second region. The gap can
      # hold only that keyword and comments, so scanning it is exact.
      # Comment lines are skipped so prose mentioning the keyword cannot
      # match.
      def region_attr_for(line, preceding, following)
        return following&.dig(:collection) unless preceding

        following_attr = following&.dig(:collection)
        opener = REGION_OPENERS[following_attr]
        if opener && following_attr != preceding[:collection]
          opener_line = (preceding[:end_line]...following[:line]).find do |ln|
            content = line_content_for(ln).strip
            !content.start_with?("--") && opener.match?(content)
          end
          return following_attr if opener_line && line > opener_line
        end

        preceding[:collection]
      end

      # ----- Tag resolution (within a scope) -----

      def find_node_in_scope(scope, tag)
        return nil unless scope

        collections_on(scope).each do |collection|
          collection.each do |item|
            next unless item.is_a?(Model::HasRemarks)
            return item if item.id == tag
          end
        end

        types = get_collection(scope, :types)
        types&.each do |type|
          result = find_enumeration_item_in_type(type, tag)
          return result if result
        end

        statements = get_collection(scope, :statements)
        statements&.each do |stmt|
          result = find_node_in_statement(stmt, tag)
          return result if result

          result = find_query_in_expression(stmt, tag)
          return result if result
        end

        nil
      end

      def find_enumeration_item_in_type(type, tag)
        return nil unless type
        return nil unless type.is_a?(Model::Declarations::Type)

        type.enumeration_items&.each do |item|
          return item if item.id == tag
        end

        ut = type.underlying_type
        return nil unless ut.is_a?(Model::DataTypes::Enumeration) && ut.items

        ut.items.each { |item| return item if item.id == tag }
        nil
      end

      def find_query_in_expression(node, tag, visited = Set.new)
        return nil unless node
        return nil unless node.is_a?(Model::ModelElement)
        return nil if visited.include?(node.object_id)

        visited.add(node.object_id)

        return node if node.is_a?(Model::Expressions::QueryExpression) && node.id == tag

        attrs = Model::ModelElement.child_attributes_registry[node.class]
        return nil unless attrs

        attrs.each do |attr|
          value = node.public_send(attr)
          case value
          when Array
            value.each do |val|
              next unless val.is_a?(Model::ModelElement)

              result = find_query_in_expression(val, tag, visited)
              return result if result
            end
          when Model::ModelElement
            result = find_query_in_expression(value, tag, visited)
            return result if result
          end
        end

        nil
      end

      def function_rule_procedure?(node)
        return false unless node

        node.is_a?(Model::Declarations::Function) ||
          node.is_a?(Model::Declarations::Rule) ||
          node.is_a?(Model::Declarations::Procedure)
      end

      # Handle prefixed tags like wr:WR1, ip:IP1, ur:UR1
      def handle_prefixed_tag(tag, containing_scope, model, schema_ids)
        prefix, id = tag.split(":")
        return nil unless id

        collection_attr = case prefix.downcase
                          when "wr" then :where_rules
                          when "ip" then :informal_propositions
                          when "ur" then :unique_rules
                          end
        return nil unless collection_attr

        collection = get_collection(containing_scope, collection_attr)
        if collection
          found = collection.find { |item| item.is_a?(Model::ModelElement) && item.id == id }
          return found if found
        end

        schema_ids.each do |schema_id|
          full_path = "#{schema_id}.#{tag.tr(':', '.')}"
          found = safe_find(model, full_path)
          return found if found
        end

        nil
      end

      # Find target for remarks inside WHERE clauses by scanning source lines
      # for `WHERE <id>:` patterns. Lives here (not in ScopeResolver) because
      # it's about WHERE-rule membership, not scope membership.
      def find_target_in_where_clause(scope, tag, remark_line)
        return nil unless supports_where_rules?(scope)

        where_rules = get_collection(scope, :where_rules)
        return nil unless where_rules&.any?

        where_clause_lines = where_clause_line_index

        where_rules.each do |wr|
          next unless wr.id

          where_clause_lines.fetch(wr.id, []).each do |line_num|
            next unless line_num < remark_line

            return create_remark_item(wr, tag) if remark_line.between?(line_num, line_num + 5)
          end
        end

        nil
      end

      # Single scan over the source lines mapping each `WHERE <id>:` label to
      # its 1-based line number, so per-remark lookups stop re-testing every
      # line against every WHERE rule's regex.
      def where_clause_line_index
        @where_clause_line_index ||= begin
          index = Hash.new { |h, k| h[k] = [] }
          source_lines_for_where_clause.each_with_index do |line, idx|
            if (match = line.match(WHERE_CLAUSE_PATTERN))
              index[match[1]] << (idx + 1)
            end
          end
          index
        end
      end

      def source_lines_for_where_clause
        # @source is set for the duration of `attach`; freed at the end.
        @source_lines_for_where_clause ||= @source.lines
      end

      def find_node_in_statement(stmt, tag)
        case stmt
        when Model::Statements::Alias
          return stmt if stmt.id == tag
        when Model::Statements::Repeat
          return stmt if stmt.id == tag
        when Model::Expressions::QueryExpression
          return stmt if stmt.id == tag
        end
        nil
      end

      def build_scope_path(node)
        return nil unless node

        parts = []
        current = node

        while current
          if current.is_a?(Model::ModelElement) && current.id
            parts.unshift(current.id)
          end

          break if current.is_a?(Model::Declarations::Schema)

          current = current.parent
        end

        parts.empty? ? nil : parts.join(".")
      end

      # ----- Path-based lookup -----

      def find_by_exact_path(model, path)
        return nil unless path
        return nil unless repository?(model) || exp_file?(model)

        result = safe_find(model, path)
        return result if result

        normalized = path.tr(":", ".")
        normalized == path ? nil : safe_find(model, normalized)
      end

      # ----- Target creation -----

      def create_implicit_remark_item_at_schema(model, item_id, schema_id)
        return nil unless repository?(model) || exp_file?(model)

        schema = safe_find(model, schema_id)
        return nil unless schema.is_a?(Model::Declarations::Schema)

        # Strip "wr:" prefix convention (e.g. "wr:IP1" → "IP1")
        ip_id = extract_ip_id(item_id)
        if ip_id && supports_informal_propositions?(schema)
          return create_or_find_informal_proposition(schema, ip_id)
        end

        return nil unless supports_remark_items?(schema)

        existing = schema.remark_items&.find { |ri| ri.id == item_id }
        return existing if existing

        create_remark_item(schema, item_id)
      end

      def create_implicit_remark_item(model, path, schema_ids = [])
        return nil unless repository?(model) || exp_file?(model)

        # Handle "wr:IP1" convention: extract parent path and IP id directly
        # so normalize_path doesn't split "wr:IP1" into "wr"."IP1" segments.
        ip_prefix_match = path.match(/\A(.+)\.(\w+):(IP\d+)\z/)
        if ip_prefix_match
          parent_path = ip_prefix_match[1]
          ip_id = ip_prefix_match[3]
          parent = safe_find(model, parent_path)
          if parent.nil? && schema_ids.any?
            schema_ids.each do |schema_id|
              parent = safe_find(model, "#{schema_id}.#{parent_path}")
              break if parent
            end
          end

          if parent && supports_informal_propositions?(parent)
            return create_or_find_informal_proposition(parent, ip_id)
          end
        end

        # A prefixed intermediate segment (wr:WR1.ip:IP2.__note) splits
        # wrong under the generic prefix-normalized walk below, so the
        # segment-aware resolution handles that class: resolve the
        # longest owned prefix (honoring the wr:/ip:/ur: prefixes
        # find() strips) and attach the first unresolved segment as the
        # remark item id on that node — `<rule>.wr:WR1.__note` lands a
        # `__note` item on WR1 (#562), not a `wr` item on the rule.
        segments = path.split(".")
        if segments.length > 2 &&
            segments[0..-2].any? { |segment| segment.include?(":") } && (owned = resolve_longest_owned_prefix(model, path, schema_ids))
          parent, item_id = owned
          return create_item_at_parent(parent, item_id)
        end

        clean_path = normalize_path(path)
        parts = clean_path.split(".")
        return nil if parts.length < 2

        (parts.length - 1).downto(1) do |i|
          parent_path = parts[0...i].join(".")
          item_id = parts[i]

          parent = safe_find(model, parent_path)

          if parent.nil? && schema_ids.any?
            schema_ids.each do |schema_id|
              parent = safe_find(model, "#{schema_id}.#{parent_path}")
              break if parent
            end
          end

          next unless parent

          return create_item_at_parent(parent, item_id)
        end

        nil
      end

      def normalize_path(path)
        return path unless path.include?(":")
        # `__note:two` is one item id (a referable note/example), not a
        # prefix:name pair to split into two path segments.
        return path if path.split(".").last.start_with?("__")

        path_part, _, item_suffix = path.rpartition(":")
        "#{path_part}.#{item_suffix}"
      end

      # Walks the tag's segments from a schema root, honoring the
      # prefix forms find() strips (wr:WR1, ip:IP1, ur:UR1), and
      # returns [node, first_unresolved_segment] for the deepest node
      # the model owns. Nil when nothing resolves.
      def resolve_longest_owned_prefix(model, path, schema_ids)
        candidate_paths = [path]
        schema_ids.each do |schema_id|
          candidate_paths << "#{schema_id}.#{path}"
        end

        candidate_paths.each do |candidate|
          segments = candidate.split(".")
          next if segments.empty?

          owned_path = segments.first
          node = safe_find(model, owned_path)
          next unless node

          segments[1..].each_with_index do |segment, index|
            stepped = safe_find(model, "#{owned_path}.#{segment}")
            # a lazily created remark item is never a path owner
            stepped = nil if stepped.is_a?(Model::Declarations::RemarkItem)
            if stepped.nil?
              return [node, segment] if index.positive?

              break
            end
            owned_path = "#{owned_path}.#{segment}"
            node = stepped
          end
        end

        nil
      end

      def create_item_at_parent(parent, item_id)
        # Strip "wr:" prefix convention (e.g. "wr:IP1" → "IP1")
        ip_id = extract_ip_id(item_id)
        if ip_id && supports_informal_propositions?(parent)
          return create_or_find_informal_proposition(parent, ip_id)
        end

        return nil unless supports_remark_items?(parent)

        existing = parent.remark_items&.find { |ri| ri.id == item_id }
        return existing if existing

        create_remark_item(parent, item_id)
      end

      def create_or_find_informal_proposition(parent, id)
        return nil unless supports_informal_propositions?(parent)

        existing = parent.informal_propositions&.find { |ip| ip.id == id }
        return existing if existing

        ip = Model::Declarations::InformalPropositionRule.new(id: id)
        ip.parent = parent
        parent.informal_propositions ||= []
        parent.informal_propositions << ip
        safe_reset_children_by_id(parent)

        remark_item = Model::Declarations::RemarkItem.new(id: id)
        remark_item.parent = ip
        ip.remark_items ||= []
        ip.remark_items << remark_item
        safe_reset_children_by_id(ip)

        remark_item
      end

      def create_remark_item(parent, id)
        item = Model::Declarations::RemarkItem.new(id: id)
        item.parent = parent
        parent.remark_items ||= []
        parent.remark_items << item
        safe_reset_children_by_id(parent)
        item
      end

      # ----- Remark storage -----

      def add_remark(node, text, format: Model::RemarkFormat::TAIL, tag: nil,
                     placement: nil, region: nil, source_offset: nil)
        return unless node
        return unless node.is_a?(Model::ModelElement)
        # An empty remark body carries no content; storing it produced
        # remarks == [""] entries (GH-363). Bare `--IPn:` informal
        # propositions keep their declarations through
        # create_or_find_informal_proposition, which does not run through
        # here — only the redundant empty-body storage drops.
        return if text.nil? || text.strip.empty?

        if supports_remarks?(node)
          if node_has_remarks?(node) && !tag.nil?
            # The differentiation contract (#679): `remarks` holds the
            # RENDERABLE (tagged) texts only — the ISO document
            # templates render `remarks` unfiltered at several sites,
            # so an untagged source comment must never land there.
            # Untagged texts live solely in `untagged_remarks`.
            node.remarks ||= []
            node.remarks << text
          end

          if tag.nil?
            remark_info = Model::RemarkInfo.new(text: text, format: format,
                                                placement: placement,
                                                region: region,
                                                source_offset: source_offset)
            node.untagged_remarks ||= []
            node.untagged_remarks << remark_info
          end
        end
      end

      # ----- Type predicates -----

      def supports_remarks?(obj)
        obj.is_a?(Model::ModelElement)
      end

      def node_has_remarks?(obj)
        obj.is_a?(Model::HasRemarks)
      end

      def supports_remark_items?(obj)
        obj.is_a?(Model::HasRemarkItems)
      end

      def supports_informal_propositions?(obj)
        obj.is_a?(Model::HasInformalPropositions)
      end

      # Extracts an IP id from a potentially prefixed item_id.
      # "wr:IP1" → "IP1", "IP1" → "IP1", "WR1" → nil
      def extract_ip_id(item_id)
        bare = item_id.sub(/\A\w+:/, "")
        bare.match?(/^IP\d+$/) ? bare : nil
      end

      def supports_where_rules?(obj)
        obj.is_a?(Model::HasWhereRules)
      end

      def repository?(obj)
        obj.is_a?(Model::Repository)
      end

      def exp_file?(obj)
        obj.is_a?(Model::ExpFile)
      end

      def cache?(obj)
        obj.is_a?(Model::Cache)
      end

      def get_schema_ids(model)
        if repository?(model) || exp_file?(model)
          model.schemas.filter_map(&:id)
        else
          []
        end
      end

      # ----- Collection access -----

      # Type-driven collection access — returns all collections for a node's type.
      def collections_on(node)
        attrs = Model::ModelElement.collection_registry[node.class]
        return [] unless attrs

        attrs.filter_map do |attr|
          col = node.public_send(attr)
          col if col.is_a?(Array)
        end
      end

      # Type-driven single collection access — returns one named collection if the type has it.
      def get_collection(node, attr_name)
        return nil unless Model::ModelElement.collection_registry[node.class]&.include?(attr_name)

        collection = node.public_send(attr_name)
        collection if collection.is_a?(Array)
      end

      # ----- Helpers -----

      def safe_find(model, path)
        return nil unless model

        model.find(path)
      rescue StandardError
        nil
      end

      def safe_reset_children_by_id(obj)
        return unless obj.respond_to?(:reset_children_by_id)

        obj.reset_children_by_id
      end

      def line_content_for(line_num)
        lines = source_lines_for_where_clause
        return "" if line_num < 1 || line_num > lines.length

        lines[line_num - 1]
      end

      def source_line_count
        source_lines_for_where_clause.length
      end
    end
  end
end
