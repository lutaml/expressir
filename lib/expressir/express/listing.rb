# frozen_string_literal: true

require "stringio"

module Expressir
  module Express
    # Declaration listing and SMRL index writers — ports of eeng
    # plugins/p11/wo-list.lisp and wo-smrl-xml.lisp (parity-ee stage 09).
    #
    # Two encodings share the same schema walk: the text declaration
    # listing (`--list`) and the `<concatenated_express_file_content_list>`
    # SMRL index XML (`--list --xml-output`). Schema blocks are sorted
    # by schema name; top-level declarations follow eeng's kind order
    # (TYPE, ENTITY, SUBTYPE_CONSTRAINT, FUNCTION, RULE, PROCEDURE —
    # alphabetical inside each kind), while the per-schema count header
    # uses eeng's own count order (TYPE, ENTITY, FUNCTION, PROCEDURE,
    # RULE, SUBTYPE_CONSTRAINT). Nested FUNCTION/PROCEDURE declarations
    # are listed (constants, locals, then nested declarations); RULE
    # bodies are not, matching eeng.
    class Listing
      # eeng's declaration order (types, entities, subtype constraints,
      # functions, rules, procedures) with the list/xml labels.
      DECL_KINDS = [
        [:types, "TYPE", "type"],
        [:entities, "ENTITY", "entity"],
        [:subtype_constraints, "SUBTYPE_CONSTRAINT", "subtype_constraint"],
        [:functions, "FUNCTION", "function"],
        [:rules, "RULE", "rule"],
        [:procedures, "PROCEDURE", "procedure"],
      ].freeze
      # FUNCTION / PROCEDURE bodies hold no nested RULEs in the model.
      NESTED_KINDS = [
        [:types, "TYPE", "type"],
        [:entities, "ENTITY", "entity"],
        [:subtype_constraints, "SUBTYPE_CONSTRAINT", "subtype_constraint"],
        [:functions, "FUNCTION", "function"],
        [:procedures, "PROCEDURE", "procedure"],
      ].freeze
      # The summary count header order in wo-list.lisp / wo-smrl-xml.lisp.
      COUNT_ORDER = [
        [:types, "TYPE"],
        [:entities, "ENTITY"],
        [:functions, "FUNCTION"],
        [:procedures, "PROCEDURE"],
        [:rules, "RULE"],
        [:subtype_constraints, "SUBTYPE_CONSTRAINT"],
      ].freeze

      def self.list(schemas, io = nil)
        new(Array(schemas)).write(:list, io)
      end

      def self.smrl_xml(schemas, io = nil, source: nil, mode: :resource)
        new(Array(schemas)).write(:smrl_xml, io, source: source, mode: mode)
      end

      def initialize(schemas)
        @schemas = schemas.compact.sort_by { |s| s.id.to_s.upcase }
      end

      def write(encoding, io = nil, source: nil, mode: :resource)
        owned = io.nil?
        io ||= +""
        case encoding
        when :list then write_list(io)
        when :smrl_xml then write_smrl_xml(io, source: source, mode: mode)
        else
          raise ArgumentError, "unknown listing encoding #{encoding.inspect}"
        end
        owned ? io : nil
      end

      private

      def write_list(io)
        @schemas.each do |schema|
          fresh_line(io)
          write_schema_list(schema, io)
        end
      end

      def write_schema_list(schema, io)
        io << "SCHEMA #{schema.id.to_s.downcase}"
        version = schema_version_text(schema)
        io << " #{version}" if version && !version.empty?
        io << ";\n\n"
        COUNT_ORDER.each do |collection, label|
          io << format("(* %-20s%4d *)\n", label,
                       Array(schema.public_send(collection)).size)
        end
        write_list_interfaces(schema, io)
        write_list_constants(schema, io)
        write_list_declarations(schema, io)
      end

      def write_list_interfaces(schema, io)
        ifaces = Array(schema.interfaces)
        return if ifaces.empty?

        io << "\n"
        ifaces.each_with_index do |iface, index|
          io << "\n" if index.positive?
          kind = if iface.kind == Model::Declarations::Interface::REFERENCE
                   "REFERENCE FROM"
                 else
                   "USE FROM"
                 end
          suffix = Array(iface.items).any? ? "(...)" : ""
          io << "    #{kind} #{schema_name_string(iface_name(iface))}#{suffix};"
        end
      end

      def write_list_constants(schema, io)
        constants = sorted_constants(schema)
        return if constants.empty?

        io << "\n"
        io << constants.map do |constant|
          "  CONSTANT #{constant.id.to_s.downcase};\n"
        end.join("\n")
        io << "  "
      end

      def write_list_declarations(schema, io)
        decls = ordered_declarations(schema, DECL_KINDS)
        return if decls.empty?

        io << "\n"
        lines = decls.flat_map { |decl| declaration_lines(decl, schema, 2) }
        io << lines.join("\n")
      end

      def declaration_lines(decl, schema, indent)
        prefix = " " * indent
        qualifier = schema.id.to_s.upcase
        case decl
        when Model::Declarations::Type
          ["#{prefix}TYPE #{qualifier}.#{decl.id.to_s.downcase};"]
        when Model::Declarations::Entity
          ["#{prefix}ENTITY #{qualifier}.#{decl.id.to_s.downcase};"]
        when Model::Declarations::SubtypeConstraint
          ["#{prefix}SUBTYPE_CONSTRAINT #{qualifier}.#{decl.id.to_s.downcase};"]
        when Model::Declarations::Rule
          ["#{prefix}RULE #{qualifier}.#{decl.id.to_s.downcase};"]
        when Model::Declarations::Function, Model::Declarations::Procedure
          callable_lines(decl, schema, indent)
        else
          []
        end
      end

      # FUNCTION / PROCEDURE: head, then nested constants, locals and
      # declarations (each level indented two more spaces), matching
      # eeng's write-object methods.
      def callable_lines(decl, schema, indent)
        label = if decl.is_a?(Model::Declarations::Function)
                  "FUNCTION"
                else
                  "PROCEDURE"
                end
        prefix = " " * indent
        inner = " " * (indent + 2)
        lines = ["#{prefix}#{label} #{schema.id.to_s.upcase}.#{decl.id.to_s.downcase};"]
        Array(decl.constants).each do |constant|
          lines << "#{inner}CONSTANT #{constant.id.to_s.downcase};"
        end
        Array(decl.variables).each do |variable|
          lines << "#{inner}LOCAL #{variable.id.to_s.downcase};"
        end
        ordered_declarations(decl, NESTED_KINDS).each do |child|
          lines.concat(declaration_lines(child, schema, indent + 2))
        end
        lines
      end

      def write_smrl_xml(io, source: nil, mode: :resource)
        io << "<!-- Written by Expressir -->\n"
        io << "<!--    #{Expressir::VERSION} -->\n"
        io << "<!-- File: #{source} -->\n" if source
        io << "<concatenated_express_file_content_list>\n\n"
        names = @schemas.map { |s| s.id.to_s.downcase }
        io << "<!-- #{@schemas.size} Schema#{'ta' unless @schemas.size == 1}:\n"
        io << "   #{names.join(', ')}\n"
        io << "-->\n"
        @schemas.each do |schema|
          fresh_line(io)
          io << "\n"
          write_schema_xml(schema, io, mode)
        end
        io << "\n</concatenated_express_file_content_list>\n"
      end

      def write_schema_xml(schema, io, mode)
        io << "<schema>#{schema_name_string(schema.id)}</schema>\n"
        version = schema_version_text(schema)
        if version && !version.empty?
          io << "   <schema_version>#{version}</schema_version>\n"
        end
        COUNT_ORDER.each do |collection, label|
          io << format("  <!-- %-20s%4d -->\n", label,
                       Array(schema.public_send(collection)).size)
        end
        write_xml_interfaces(schema, io)
        write_xml_constants(schema, io)
        write_xml_declarations(schema, io, mode)
      end

      def write_xml_interfaces(schema, io)
        ifaces = Array(schema.interfaces)
        return if ifaces.empty?

        io << "\n"
        ifaces.each_with_index do |iface, index|
          io << "\n" if index.positive?
          tag = if iface.kind == Model::Declarations::Interface::REFERENCE
                  "reference-from"
                else
                  "use-from"
                end
          suffix = Array(iface.items).any? ? "(...)" : ""
          io << "    <#{tag}>#{schema_name_string(iface_name(iface))}#{suffix}</#{tag}>"
        end
      end

      def write_xml_constants(schema, io)
        constants = sorted_constants(schema)
        return if constants.empty?

        io << "\n"
        io << constants.map do |constant|
          "  <constant>#{constant.id.to_s.downcase}</constant>\n"
        end.join("\n")
        io << "  "
      end

      def write_xml_declarations(schema, io, mode)
        decls = ordered_declarations(schema, DECL_KINDS)
        return if decls.empty?

        io << "\n"
        lines = decls.map { |decl| xml_declaration_line(decl, schema, mode) }
        io << lines.join("\n")
      end

      def xml_declaration_line(decl, schema, mode)
        kind = xml_kind_for(decl)
        qualified = "#{schema_name_string(schema.id)}.#{xml_decl_name(decl, kind, mode)}"
        "  <#{kind}>#{qualified}</#{kind}>"
      end

      def xml_kind_for(decl)
        case decl
        when Model::Declarations::Type then "type"
        when Model::Declarations::Entity then "entity"
        when Model::Declarations::SubtypeConstraint then "subtype_constraint"
        when Model::Declarations::Function then "function"
        when Model::Declarations::Rule then "rule"
        when Model::Declarations::Procedure then "procedure"
        end
      end

      # eeng's wo-smrl-xml arm-mode entity casing capitalises the entity
      # name (`E_a`); every other kind and mode is downcased.
      def xml_decl_name(decl, kind, mode)
        name = decl.id.to_s
        return name.downcase unless kind == "entity" && arm_mode?(mode)

        name.downcase.capitalize
      end

      def arm_mode?(mode)
        mode.to_s.downcase.start_with?("arm")
      end

      def ordered_declarations(container, kinds)
        kinds.flat_map do |collection, _label, _tag|
          Array(container.public_send(collection))
            .sort_by { |decl| decl.id.to_s.upcase }
        end
      end

      def sorted_constants(schema)
        Array(schema.constants).sort_by { |c| c.id.to_s.upcase }
      end

      def schema_version_text(schema)
        version = schema.version
        return nil if version.nil?

        if version.is_a?(Model::Declarations::SchemaVersion)
          version.value.to_s
        else
          version.to_s
        end
      end

      # eeng's schema-name-string: names ending in arm/mim/arm_lf/mim_lf
      # are title-cased (first letter only); everything else downcased.
      def schema_name_string(name)
        return "" unless name

        text = name.to_s.downcase
        len = text.length
        if (len > 3 && text.end_with?("arm")) ||
            (len > 6 && text.end_with?("arm_lf")) ||
            (len > 3 && text.end_with?("mim")) ||
            (len > 6 && text.end_with?("mim_lf"))
          text.capitalize
        else
          text
        end
      end

      def iface_name(iface)
        iface.schema.is_a?(String) ? iface.schema : iface.schema&.id
      end

      # eeng's fresh-line: newline only when the stream is not already
      # at the start of a line.
      def fresh_line(io)
        io << "\n" unless io.empty? || io.end_with?("\n")
      end
    end
  end
end
