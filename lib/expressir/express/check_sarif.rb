# frozen_string_literal: true

require "json"
require "pathname"

module Expressir
  module Express
    # SARIF 2.1.0 report for Checker notes (expressir#1040).
    #
    # Renders a checker run as the OASIS SARIF static-analysis interchange
    # document so CI surfaces (GitHub code scanning, upload-sarif) can
    # annotate pull requests from `expressir validate check --format sarif`.
    #
    # The document is deterministic: results sort by location, then rule
    # id and message; rules sort by id; and no wall-clock or host-specific
    # data enters the output. Locations use the file each schema was
    # parsed from (relative to the working directory when inside it) and a
    # region computed from the source offsets the parser attaches: the
    # offending node when the checker ran over the Ruby model, otherwise
    # the schema declaration the note names. Regions are omitted when no
    # source offset or source text is available.
    class CheckSarif
      SARIF_VERSION = "2.1.0"
      SARIF_SCHEMA = "https://json.schemastore.org/sarif-2.1.0.json"
      TOOL_NAME = "Expressir"
      TOOL_URI = "https://github.com/expressir/expressir"
      HELP_URI = "https://github.com/expressir/expressir/blob/main/docs/_guides/reference/checker.adoc"

      # Bytes searched past a node's source offset for its identifier.
      NAME_WINDOW = 2048

      # Declaration keywords that may legitimately start at byte 0; the
      # parser reports source_offset=0 for leaf nodes it cannot place, and
      # those must not be treated as the top of the file.
      DECL_KEYWORDS = %w[
        SCHEMA ENTITY TYPE FUNCTION PROCEDURE RULE CONSTANT VARIABLE
        USE REFERENCE END_SCHEMA END_ENTITY END_TYPE END_FUNCTION
        END_PROCEDURE END_RULE END_CONSTANT END_VARIABLE
      ].freeze

      # Clause citations inside a note message: "(12.6)", "(12.6.1, 12.3.1)".
      CLAUSE_PATTERN = /\((\d+(?:\.\d+)*(?:\s*,\s*\d+(?:\.\d+)*)*)\)/

      LEVEL_RANK = { "note" => 0, "warning" => 1, "error" => 2 }.freeze
      LEVELS = {
        "error" => "error",
        "warning" => "warning",
        "note" => "note",
        "info" => "note",
        "information" => "note",
        "hint" => "note",
      }.freeze
      DEFAULT_LEVEL = "warning"

      # Rule metadata keyed by Checker note id (the keys match
      # Expressir::Reference::NoteCatalog.ids). `clause` mirrors the
      # Checker's own citation where its message carries one; otherwise
      # it is the ISO 10303-11:2004 clause the check enforces, and nil
      # for checks that are reference-tool conventions with no clause.
      RULES = {
        "check_agg_type" => {
          description: "Aggregate attribute bounds are inverted (lower bound exceeds upper bound).",
          clause: "8.2",
        },
        "check_attrib_name_fun" => {
          description: "Entity attribute name shadows a function of the same schema.",
        },
        "check_attribute_redeclaration" => {
          description: "Redeclared attribute does not name a supertype carrying that attribute.",
          clause: "9.2.3.4",
        },
        "check_constant_type" => {
          description: "Constant type does not resolve to a visible type or entity.",
          clause: "9.4",
        },
        "check_dialect_2004_only" => {
          description: "Declaration is not part of ISO 10303-11:1994.",
          clause: "8.4.1, 8.4.2, 9, Annex G",
        },
        "check_dialect_deprecated" => {
          description: "Inline subtype constraint syntax is deprecated in ISO 10303-11:2004.",
          clause: "Annex K",
        },
        "check_dialect_mixed" => {
          description: "Schema mixes 2004-only declarations with edition-1 inline subtype constraint syntax.",
          clause: "8.4.1, 8.4.2, Annex K",
        },
        "check_duplicate_declaration" => {
          description: "Duplicate declaration of a name in the same schema.",
          clause: "10.1",
        },
        "check_enumeration_extended_type" => {
          description: "Enumeration BASED_ON target does not resolve to a type.",
          clause: "8.4.1",
        },
        "check_expr_assignment_type" => {
          description: "Assigned value is incompatible with the variable's declared type.",
          clause: "13.2.1, 12.11",
        },
        "check_expr_initializer_type" => {
          description: "Initializer is incompatible with the declared type.",
          clause: "12.11",
        },
        "check_expr_operand_domain" => {
          description: "Operand is outside the domain required by the operator or expression.",
          clause: "12.1, 12.2, 12.3, 12.4, 12.5, 12.6, 13.5, 13.6",
        },
        "check_expr_return" => {
          description: "RETURN expression does not match the declared return type, or a procedure returns an expression.",
          clause: "13.7, 12.11",
        },
        "check_expr_unique_duplicate" => {
          description: "Duplicate UNIQUE rule label.",
          clause: "9.4",
        },
        "check_expr_where_boolean" => {
          description: "WHERE rule expression is not logical.",
          clause: "9.4",
        },
        "check_fun_return_type" => {
          description: "Function return type does not resolve to a visible type or entity.",
          clause: "9.5.1",
        },
        "check_interface_kind_restriction" => {
          description: "Interface resource is not a kind the interface clause may import.",
          clause: "11.1, 11.2",
        },
        "check_inverse_attrib_ref" => {
          description: "INVERSE attribute does not name an existing attribute on its target entity.",
          clause: "9.2.1.3",
        },
        "check_inverse_derive" => {
          description: "INVERSE attribute pairs with a DERIVED attribute.",
          clause: "9.2.1.3",
        },
        "check_inverse_entity" => {
          description: "INVERSE target is not an entity.",
          clause: "9.2.1.3",
        },
        "check_inverse_inverse" => {
          description: "INVERSE attribute pairs with another INVERSE attribute.",
          clause: "9.2.1.3",
        },
        "check_local_type" => {
          description: "Local variable type does not resolve to a visible type or entity.",
          clause: "9.5.4",
        },
        "check_parameter_type" => {
          description: "Parameter or RULE FOR entity type does not resolve to a visible type or entity.",
          clause: "9.5.3",
        },
        "check_schema_iface_resource_duplicate" => {
          description: "Interface repeats resources already imported by an earlier interface to the same schema.",
          clause: "11",
        },
        "check_schema_interface_redundant" => {
          description: "Redundant same-kind interface to an already interfaced schema.",
          clause: "11",
        },
        "check_select_extended_type" => {
          description: "SELECT BASED_ON target does not resolve to a type.",
          clause: "8.4.2",
        },
        "check_select_named_type" => {
          description: "SELECT item does not name an existing TYPE or ENTITY.",
          clause: "8.4.2",
        },
        "check_self_schema_reference" => {
          description: "String reference is prefixed with the current schema name instead of the defining schema.",
          clause: "10",
        },
        "check_string_no_attribute" => {
          description: "String reference names an attribute not declared on the target entity.",
        },
        "check_string_no_entity" => {
          description: "String reference names an entity or item not declared in the target schema.",
        },
        "check_string_no_schema" => {
          description: "String reference names a schema not declared in the repository.",
        },
        "check_string_reference" => {
          description: "String reference does not match the reference format (A-Z, 0-9, '_' and '.').",
        },
        "check_subtype_cycle" => {
          description: "Subtype inheritance forms a cycle.",
          clause: "9.2.3.1",
        },
        "check_subtype_ref" => {
          description: "Subtype entity named in SUBTYPE OF does not exist.",
          clause: "9.2.3.1",
        },
        "check_subtypeof_invalid" => {
          description: "SUBTYPE OF target is not an entity.",
          clause: "9.2.3.1",
        },
        "check_supertype_ref" => {
          description: "Supertype or subtype-constraint reference does not name an existing entity.",
          clause: "9.2.3.2",
        },
        "check_unique_name_pattern" => {
          description: "UNIQUE rule label does not follow the UR<n> pattern.",
        },
        "check_unresolved_ref" => {
          description: "Reference does not resolve to a declared item.",
          clause: "10",
        },
        "check_where_name_pattern" => {
          description: "WHERE rule label does not follow the WR<n> pattern.",
        },
        "qualified_attrib_attr_not_found" => {
          description: "Group-qualified attribute does not exist on the named entity.",
          clause: "12.7.4",
        },
        "qualified_attrib_group_not_ancestor" => {
          description: "Group qualifier names an entity that is not a supertype of the owning entity.",
          clause: "12.7.4",
        },
        "qualified_attrib_group_not_found" => {
          description: "Group qualifier does not resolve to an entity.",
          clause: "12.7.4",
        },
      }.freeze

      # @param repository [Expressir::Model::Repository, nil] parsed
      #   repository the notes were raised over (supplies schema -> file
      #   wiring)
      # @param notes [Array<Expressir::Express::Checker::Note>] checker
      #   findings
      # @param tool_version [String, nil] driver version override
      # @param inline_source [String, nil] EXPRESS source text for inline
      #   models parsed without a file, so regions can still be computed
      #   (expressir#1098)
      # @param artifact_path [String, nil] artifactLocation URI for
      #   inline models (a label only; defaults to <schema id>.exp)
      def initialize(repository, notes, tool_version: nil, inline_source: nil,
                     artifact_path: nil)
        @repository = repository
        @notes = Array(notes)
        @tool_version = (tool_version || Expressir::VERSION).to_s
        @inline_source = inline_source
        @artifact_path = artifact_path
        @schemas = build_schema_index
        @sources = {}
        @line_maps = {}.compare_by_identity
      end

      # @return [Hash] the SARIF 2.1.0 document with string keys
      def to_h
        @to_h ||= build_document
      end

      # @return [String] pretty-printed JSON of {#to_h}
      def to_json(*_args)
        JSON.pretty_generate(to_h)
      end

      private

      def build_document
        observations = observations()
        rule_ids = observations.map { |o| o[:rule_id] }.uniq.sort
        rule_index = rule_ids.each_with_index.to_h

        {
          "$schema" => SARIF_SCHEMA,
          "version" => SARIF_VERSION,
          "runs" => [
            {
              "tool" => {
                "driver" => {
                  "name" => TOOL_NAME,
                  "version" => @tool_version,
                  "informationUri" => TOOL_URI,
                  "rules" => rule_ids.map { |id| rule_entry(id, observations) },
                },
              },
              "columnKind" => "unicodeCodePoints",
              "results" => observations.map { |o| result_entry(o, rule_index) },
            },
          ],
        }
      end

      def observations
        list = @notes.map { |note| observation_for(note) }
        list.sort_by do |o|
          [
            o[:uri].to_s,
            o[:region] ? o[:region]["startLine"].to_i : 0,
            o[:region] ? o[:region]["startColumn"].to_i : 0,
            o[:rule_id],
            o[:message],
          ]
        end
      end

      def observation_for(note)
        schema = schema_for(note)
        path = schema&.file
        bytes = source_for(path)
        {
          rule_id: note.id.to_s,
          level: level_for(note.respond_to?(:severity) ? note.severity : nil),
          message: note.message.to_s,
          schema: schema_name(note),
          clause: clause_from_message(note.message.to_s),
          uri: uri_for(path, schema),
          region: region_for_note(note, schema, bytes),
        }
      end

      def rule_entry(id, observations)
        meta = RULES[id] || {}
        levels = observations.select { |o| o[:rule_id] == id }.map { |o| o[:level] }
        entry = {
          "id" => id,
          "shortDescription" => {
            "text" => meta[:description] || id.tr("_", " "),
          },
          "helpUri" => HELP_URI,
          "defaultConfiguration" => {
            "level" => levels.max_by { |l| LEVEL_RANK[l] || 0 } || DEFAULT_LEVEL,
          },
        }
        entry["properties"] = { "clause" => meta[:clause] } if meta[:clause]
        entry
      end

      def result_entry(observation, rule_index)
        result = {
          "ruleId" => observation[:rule_id],
          "ruleIndex" => rule_index.fetch(observation[:rule_id]),
          "level" => observation[:level],
          "message" => { "text" => observation[:message] },
          "locations" => [
            {
              "physicalLocation" => physical_location(observation),
            },
          ],
        }
        props = result_properties(observation)
        result["properties"] = props unless props.empty?
        result
      end

      def physical_location(observation)
        location = {
          "artifactLocation" => { "uri" => observation[:uri] },
        }
        location["region"] = observation[:region] if observation[:region]
        location
      end

      def result_properties(observation)
        props = {}
        schema = observation[:schema]
        props["schema"] = schema if schema && !schema.empty?
        props["clause"] = observation[:clause] if observation[:clause]
        props
      end

      def level_for(severity)
        LEVELS.fetch(severity.to_s.downcase, DEFAULT_LEVEL)
      end

      def clause_from_message(message)
        message[CLAUSE_PATTERN, 1]&.strip
      end

      # ---- schema and source lookup ----

      def build_schema_index
        return {} unless @repository.respond_to?(:schemas)

        Array(@repository.schemas).compact.each_with_object({}) do |schema, index|
          id = schema.respond_to?(:id) ? schema.id.to_s : ""
          next if id.empty?

          index[id.downcase] ||= schema
        end
      end

      def schema_for(note)
        name = schema_name(note)
        return nil if name.nil? || name.empty?

        @schemas[name.downcase]
      end

      def schema_name(note)
        schema = note.respond_to?(:schema) ? note.schema : nil
        return nil if schema.nil?

        name = schema.respond_to?(:id) ? schema.id : schema
        name.nil? || name.to_s.empty? ? nil : name.to_s
      end

      # Raw source bytes for a path, BOM-stripped to match the parser's
      # source offsets. Cached per path; nil when unreadable. For inline
      # models without a file path, the inline source bytes are used.
      def source_for(path)
        if path.nil? || path.to_s.empty?
          return nil if @inline_source.nil?
          return @sources[:inline] if @sources.key?(:inline)

          return @sources[:inline] = strip_bom(@inline_source.b)
        end
        return @sources[path] if @sources.key?(path)

        @sources[path] = begin
          strip_bom(File.binread(path))
        rescue SystemCallError, IOError
          nil
        end
      end

      def strip_bom(bytes)
        if bytes.bytesize >= 3 && bytes.getbyte(0) == 0xEF &&
            bytes.getbyte(1) == 0xBB && bytes.getbyte(2) == 0xBF
          bytes.byteslice(3..)
        else
          bytes
        end
      end

      # ---- artifact URI ----

      def uri_for(path, schema)
        if @artifact_path && !@artifact_path.to_s.empty?
          return escape_uri(@artifact_path.to_s.tr("\\", "/"))
        end

        if path.nil? || path.to_s.empty?
          name = schema.respond_to?(:id) ? schema.id.to_s : ""
          return name.empty? ? "unknown.exp" : "#{name}.exp"
        end

        normalize_uri(path.to_s)
      end

      # Artifact URIs are relative to the working directory when the file
      # lives under it (the repository-root convention code scanning
      # expects); files outside keep their absolute path.
      def normalize_uri(path)
        expanded = File.expand_path(path)
        relative = begin
          Pathname.new(expanded).relative_path_from(Pathname.new(Dir.pwd)).to_s
        rescue ArgumentError
          path
        end
        uri = relative.start_with?("..") ? expanded : relative
        escape_uri(uri.tr("\\", "/"))
      end

      def escape_uri(path)
        path.gsub("%", "%25").gsub(" ", "%20").gsub("#", "%23").gsub("?", "%3F")
      end

      # ---- regions ----

      def region_for_note(note, schema, bytes)
        return nil unless bytes

        node = note.respond_to?(:node) ? note.node : nil
        span = node ? node_span(node, bytes) : nil
        span ||= schema_span(schema, bytes)
        return nil unless span

        region_for(bytes, span[0], span[1])
      end

      def node_span(node, bytes)
        offset = node_offset(node, bytes)
        return nil unless offset

        id = node.respond_to?(:id) ? node.id.to_s : ""
        return id_span(bytes, offset, id) unless id.empty?

        length = if node.respond_to?(:source_length) && node.source_length.to_i.positive?
                   node.source_length.to_i
                 else
                   1
                 end
        [offset, length]
      end

      def schema_span(schema, bytes)
        return nil unless schema && bytes

        offset = node_offset(schema, bytes)
        return nil unless offset

        id = schema.respond_to?(:id) ? schema.id.to_s : ""
        id_span(bytes, offset, id)
      end

      def node_offset(node, bytes)
        offset = node.respond_to?(:source_offset) ? node.source_offset : nil
        return nil unless offset.is_a?(Integer)
        return offset if offset.positive? && offset < bytes.bytesize
        return 0 if offset.zero? && declaration_at_start?(bytes)

        nil
      end

      def declaration_at_start?(bytes)
        head = bytes.byteslice(0, 32).to_s.force_encoding(Encoding::BINARY).lstrip
        upcased = head.upcase
        DECL_KEYWORDS.any? { |keyword| upcased.start_with?(keyword) }
      end

      # Locates the node's identifier near its source offset so the region
      # marks the declaration name rather than the leading keyword.
      def id_span(bytes, offset, id)
        return [offset, 1] if id.nil? || id.empty?

        window_end = [offset + NAME_WINDOW, bytes.bytesize].min
        window = bytes.byteslice(offset, window_end - offset).to_s
        match = /\b#{Regexp.escape(id)}\b/i.match(window)
        start = match ? offset + match.pre_match.bytesize : offset
        [start, id.bytesize]
      end

      def region_for(bytes, start, length)
        return nil if start.nil? || start.negative? || start >= bytes.bytesize

        length = 1 unless length.is_a?(Integer) && length.positive?
        end_offset = [start + length, bytes.bytesize].min
        line_map = line_map_for(bytes)
        start_line = line_map.line_number(start)
        start_column = column_at(bytes, line_map, start_line, start)
        end_line = line_map.line_number(end_offset)
        end_column = column_at(bytes, line_map, end_line, end_offset)

        if end_line < start_line ||
            (end_line == start_line && end_column <= start_column)
          end_line = start_line
          end_column = start_column + 1
        end

        {
          "startLine" => start_line,
          "startColumn" => start_column,
          "endLine" => end_line,
          "endColumn" => end_column,
        }
      end

      def line_map_for(bytes)
        @line_maps[bytes] ||= LineMap.new(bytes)
      end

      # 1-based column of a byte offset within its 1-based line, counted
      # in Unicode code points (LineMap gives the byte line start).
      def column_at(bytes, line_map, line, offset)
        line_start = line_map.line_start(line) || 0
        prefix = bytes.byteslice(line_start, offset - line_start).to_s
        text = prefix.dup.force_encoding(Encoding::UTF_8)
        chars = text.valid_encoding? ? text.length : prefix.bytesize
        chars + 1
      end
    end
  end
end
