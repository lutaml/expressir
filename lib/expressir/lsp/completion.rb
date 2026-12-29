# frozen_string_literal: true

module Expressir
  module Lsp
    # Scope-aware completion candidates at a document position: declared
    # identifiers reachable through the enclosing scopes and USE/REFERENCE
    # interfaces, ISO 10303-11 Annex B builtins, contextual keywords, and
    # entity attribute lists after `SELF\...` / dotted qualifiers.
    class Completion
      SCOPE_CLASSES = [
        Model::Declarations::Schema,
        Model::Declarations::Entity,
        Model::Declarations::Type,
        Model::Declarations::Function,
        Model::Declarations::Procedure,
        Model::Declarations::Rule,
      ].freeze

      SCHEMA_KEYWORDS = %w[
        CONSTANT ENTITY FUNCTION PROCEDURE REFERENCE RULE SUBTYPE_CONSTRAINT
        TYPE USE
      ].freeze

      EXPRESSION_KEYWORDS = %w[
        AND CASE DIV ELSE END END_CASE END_LOCAL END_REPEAT FOR IF IN LIKE
        LOCAL MOD NOT OF OR QUERY REPEAT RETURN SKIP THEN UNTIL WHILE XOR
        TRUE FALSE UNKNOWN SELF
      ].freeze

      SELF_PREFIX = /(?<![A-Za-z0-9_])SELF\\(?<partial>[A-Za-z0-9_]*)\z/i
      SELF_QUALIFIER = /(?<![A-Za-z0-9_])SELF\\(?<name>[A-Za-z][A-Za-z0-9_]*)
                        (?<tail>(?:\.[A-Za-z][A-Za-z0-9_]*)*)
                        \.(?<partial>[A-Za-z0-9_]*)\z/x
      QUALIFIER = /(?<![A-Za-z0-9_])(?<name>[A-Za-z][A-Za-z0-9_]*)
                   (?<tail>(?:\.[A-Za-z][A-Za-z0-9_]*)*)
                   \.(?<partial>[A-Za-z0-9_]*)\z/x
      PARTIAL = /(?<![A-Za-z0-9_])[A-Za-z][A-Za-z0-9_]*\z/

      Cursor = Struct.new(:partial, :start_byte, :mode, :segments,
                          keyword_init: true)
      Entry = Struct.new(:label, :kind, :detail, :node, keyword_init: true)

      def initialize(workspace, document)
        @workspace = workspace
        @document = document
      end

      def at(position)
        return [] unless @document

        byte = @document.byte_offset(position["line"].to_i,
                                     position["character"].to_i)
        return [] unless byte

        cursor = cursor_at(byte)
        case cursor.mode
        when :self_prefix then self_prefix_items(cursor, byte)
        when :qualified then qualified_items(cursor, byte)
        else plain_items(cursor, byte)
        end
      end

      private

      def cursor_at(byte)
        before = @document.text.byteslice(0, byte).to_s
        if (match = SELF_PREFIX.match(before))
          return cursor(match[:partial], byte, :self_prefix)
        end

        if (match = SELF_QUALIFIER.match(before))
          chain = ["SELF\\#{match[:name]}"] + tail_segments(match[:tail])
          return cursor(match[:partial], byte, :qualified, chain)
        end

        if (match = QUALIFIER.match(before))
          chain = [match[:name]] + tail_segments(match[:tail])
          return cursor(match[:partial], byte, :qualified, chain)
        end

        cursor(before[PARTIAL].to_s, byte, :plain)
      end

      def cursor(partial, byte, mode, chain = nil)
        Cursor.new(partial: partial, start_byte: byte - partial.bytesize,
                   mode: mode, segments: chain)
      end

      def tail_segments(tail)
        tail.to_s.scan(/\.([A-Za-z][A-Za-z0-9_]*)/).flatten
      end

      def plain_items(cursor, byte)
        scope = scope_chain(byte)
        entries = if top_level?(scope)
                    keyword_entries(scope)
                  else
                    declaration_entries(scope) + builtin_entries +
                      keyword_entries(scope)
                  end
        format_entries(entries, cursor)
      end

      def self_prefix_items(cursor, byte)
        scope = scope_chain(byte)
        entity = enclosing_entity(scope)
        return [] unless entity

        entities = [entity, *entity_supertypes(entity, scope)].uniq
        entries = entities.filter_map do |candidate|
          entry_for(candidate) if candidate.respond_to?(:id) && candidate.id
        end
        format_entries(entries, cursor)
      end

      def qualified_items(cursor, byte)
        scope = scope_chain(byte)
        node = resolve_chain(cursor.segments, scope)
        return [] unless node

        entity = entity_of(node, scope)
        return [] unless entity

        format_entries(entity_attribute_entries(entity), cursor)
      end

      def top_level?(scope)
        scope.empty? || scope.first.is_a?(Model::Declarations::Schema)
      end

      def scope_chain(byte)
        return [] unless @document.file

        line = @document.position(byte)["line"] + 1
        scopes = @document.position_index.nodes.filter_map do |entry|
          node = entry[:node]
          next unless scope_node?(node)
          next unless entry[:line] && entry[:end_line]
          next unless line.between?(entry[:line], entry[:end_line])
          next if entry[:position] && entry[:position] > byte

          node
        end
        scopes.uniq.sort_by { |node| -depth(node) }
      end

      def scope_node?(node)
        SCOPE_CLASSES.any? { |klass| node.is_a?(klass) }
      end

      def depth(node)
        count = 0
        current = node
        while current
          count += 1
          current = current.parent
        end
        count
      end

      def enclosing_entity(scope)
        scope.find { |node| node.is_a?(Model::Declarations::Entity) }
      end

      def resolve_chain(chain, scope)
        first = chain.first.to_s
        node = if first.start_with?("SELF\\")
                 resolve_self_entity(first.delete_prefix("SELF\\"), scope)
               elsif first.casecmp?("self")
                 enclosing_entity(scope)
               else
                 lookup_in_scope(first, scope)
               end
        chain.drop(1).each do |segment|
          return nil unless node

          node = member_of(node, segment, scope)
        end
        node
      end

      def resolve_self_entity(name, scope)
        entity = enclosing_entity(scope)
        return nil unless entity
        return entity if name.to_s.casecmp?(entity.id.to_s)

        entity_supertypes(entity, scope).find do |candidate|
          candidate.id.to_s.casecmp?(name.to_s)
        end
      end

      def member_of(node, name, scope)
        entity = entity_of(node, scope)
        return nil unless entity

        entity_attributes(entity).find do |attribute|
          attribute.id.to_s.casecmp?(name.to_s)
        end
      end

      def entity_of(node, scope)
        case node
        when Model::Declarations::Entity
          node
        when Model::Declarations::Attribute, Model::Declarations::Variable,
             Model::Declarations::Parameter, Model::Declarations::Constant
          resolved = resolve_type_node(node.type, scope)
          resolved if resolved.is_a?(Model::Declarations::Entity)
        end
      end

      def resolve_type_node(type, scope)
        return nil unless type

        if type.is_a?(Model::References::SimpleReference)
          resolved = @workspace.resolve_reference(@document, type)
          return resolved[:node] if resolved && resolved[:node]

          lookup_in_scope(type.id, scope)
        elsif type.respond_to?(:id) && type.id
          lookup_in_scope(type.id, scope)
        end
      end

      def lookup_in_scope(name, scope)
        scope.each do |scope_node|
          entry = scope_declarations(scope_node).find do |candidate|
            candidate.label.to_s.casecmp?(name.to_s)
          end
          return entry.node if entry&.node
        end
        nil
      end

      def entity_supertypes(entity, scope)
        direct = Array(entity.subtype_of).filter_map do |reference|
          resolved = @workspace.resolve_reference(@document, reference)
          if resolved && resolved[:node].is_a?(Model::Declarations::Entity)
            resolved[:node]
          elsif reference.respond_to?(:id) && reference.id
            candidate = lookup_in_scope(reference.id, scope)
            candidate if candidate.is_a?(Model::Declarations::Entity)
          end
        end
        closure = begin
          Array(entity.supertype_closure)
        rescue StandardError
          []
        end
        (direct + closure).uniq
      end

      def entity_attributes(entity)
        own = Array(entity.attributes) +
          Array(entity.derived_attributes) +
          Array(entity.inverse_attributes)
        inherited = begin
          Array(entity.inherited_explicit_attributes)
        rescue StandardError
          []
        end
        (own + inherited).select { |attr| attr.respond_to?(:id) && attr.id }
      end

      def entity_attribute_entries(entity)
        entity_attributes(entity).filter_map { |attr| entry_for(attr) }
      end

      def declaration_entries(scope)
        scope.flat_map { |node| scope_declarations(node) }
      end

      def scope_declarations(node)
        case node
        when Model::Declarations::Schema
          schema_declarations(node)
        when Model::Declarations::Entity
          entity_attribute_entries(node)
        when Model::Declarations::Function, Model::Declarations::Procedure,
             Model::Declarations::Rule
          body_declarations(node)
        when Model::Declarations::Type
          node_entries(Array(node.enumeration_items))
        else
          []
        end
      end

      def schema_declarations(schema)
        entries = schema_own_entries(schema)
        Array(schema.interfaces).each do |interface|
          entries.concat(interface_declarations(interface))
        end
        entries
      end

      def schema_own_entries(schema, allow: nil)
        collections = %i[entities types functions procedures rules constants]
        collections.each_with_object([]) do |collection, entries|
          Array(schema.public_send(collection)).each do |node|
            next if allow&.none? { |klass| node.is_a?(klass) }

            entries << entry_for(node) if node.respond_to?(:id) && node.id
            next unless node.is_a?(Model::Declarations::Type)

            entries.concat(node_entries(Array(node.enumeration_items)))
          end
        end.compact
      end

      def interface_declarations(interface)
        target = @workspace.schema_by_id(interface.schema&.id)
        return [] unless target

        items = Array(interface.items)
        if items.empty?
          return [] if interface.kind == Model::Declarations::Interface::REFERENCE

          schema_own_entries(
            target[:schema],
            allow: Model::Declarations::Schema::USE_ITEM_KINDS,
          )
        else
          interface_item_entries(interface, target[:schema])
        end
      end

      def interface_item_entries(interface, target_schema)
        Array(interface.items).filter_map do |item|
          local_name = item.id || item.ref&.id
          next unless local_name

          base = item.ref&.id && target_schema.find(item.ref.id)
          next entry_for(base, label: local_name) if base

          Entry.new(label: local_name, kind: 18,
                    detail: "imported from #{interface.schema&.id}")
        end
      end

      def body_declarations(node)
        collections = %i[parameters variables constants types entities
                         functions procedures]
        collections.each_with_object([]) do |collection, entries|
          Array(node.public_send(collection)).each do |child|
            entries << entry_for(child) if child.respond_to?(:id) && child.id
            next unless child.is_a?(Model::Declarations::Type)

            entries.concat(node_entries(Array(child.enumeration_items)))
          end
        end.compact
      end

      def node_entries(nodes)
        Array(nodes).filter_map do |node|
          entry_for(node) if node.respond_to?(:id) && node.id
        end
      end

      def entry_for(node, label: nil)
        return nil unless node

        Entry.new(label: label || node.id.to_s, kind: kind_for(node),
                  detail: detail_for(node), node: node)
      end

      def builtin_entries
        functions = Syntax::BUILTIN_FUNCTIONS.map do |name|
          Entry.new(label: name, kind: 3, detail: "builtin function")
        end
        types = Syntax::BUILTIN_TYPES.map do |name|
          Entry.new(label: name, kind: 25, detail: "builtin type")
        end
        functions + types
      end

      def keyword_entries(scope)
        keywords = if top_level?(scope)
                     scope.empty? ? SCHEMA_KEYWORDS + ["SCHEMA"] : SCHEMA_KEYWORDS
                   else
                     EXPRESSION_KEYWORDS
                   end
        keywords.map do |keyword|
          Entry.new(label: keyword, kind: 14, detail: "keyword")
        end
      end

      def format_entries(entries, cursor)
        seen = {}
        entries.each_with_object([]) do |entry, items|
          label = entry.label.to_s
          key = label.downcase
          next if label.empty? || seen[key]

          seen[key] = true
          items << completion_item(entry, label, cursor)
        end
      end

      def completion_item(entry, label, cursor)
        item = {
          "label" => label,
          "kind" => entry.kind,
          "textEdit" => {
            "range" => {
              "start" => @document.position(cursor.start_byte),
              "end" => @document.position(cursor.start_byte +
                                          cursor.partial.bytesize),
            },
            "newText" => label,
          },
        }
        item["detail"] = entry.detail if entry.detail
        item
      end

      def kind_for(node)
        case node
        when Model::Declarations::Entity then 7
        when Model::Declarations::Type then 25
        when Model::DataTypes::EnumerationItem then 20
        when Model::Declarations::Function, Model::Declarations::Procedure,
             Model::Declarations::Rule
          3
        when Model::Declarations::Constant then 21
        when Model::Declarations::Attribute then 5
        when Model::Declarations::Variable, Model::Declarations::Parameter
          6
        else 18
        end
      end

      def detail_for(node)
        case node
        when Model::Declarations::Entity then "entity"
        when Model::Declarations::Type then "type"
        when Model::DataTypes::EnumerationItem then "enumeration item"
        when Model::Declarations::Function then "function"
        when Model::Declarations::Procedure then "procedure"
        when Model::Declarations::Rule then "rule"
        when Model::Declarations::Constant then "constant"
        when Model::Declarations::DerivedAttribute then "derived attribute"
        when Model::Declarations::InverseAttribute then "inverse attribute"
        when Model::Declarations::Attribute then "attribute"
        when Model::Declarations::Variable then "variable"
        when Model::Declarations::Parameter then "parameter"
        else node.class.name.to_s.split("::").last.to_s.downcase
        end
      end
    end
  end
end
