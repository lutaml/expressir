# frozen_string_literal: true

require "moxml"

module Expressir
  module Interop
    # UML 2.5.1 / XMI 2.5.1 export of an EXPRESS schema (expressir#1007,
    # expressir#1090).
    #
    # Entities become uml:Class packaged elements; SUBTYPE OF becomes a
    # uml:Generalization; explicit attributes become uml:Property with
    # a type IDREF and lower/upper multiplicity (OPTIONAL → 0..1,
    # aggregates → declared bounds, * for unbounded); DERIVE and INVERSE
    # attributes become derived properties; ENUMERATION becomes
    # uml:Enumeration with owned literals; SELECT becomes a uml:DataType
    # documenting its members and a uml:Dependency per resolved member;
    # defined types become uml:DataType generalizing their underlying
    # classifier; built-in types become uml:PrimitiveType elements.
    #
    # WHERE/UNIQUE rules, derived expressions, subtype constraints,
    # functions, procedures, rules and constants are emitted as UML
    # constraints (uml:Constraint with a uml:OpaqueExpression EXPRESS
    # body) and static uml:Operation/ownedParameter elements on a
    # schema-scope class. GENERIC and GENERIC_ENTITY become uml:DataType
    # elements (one per distinct type label); schema imports become
    # external uml:Package elements carrying declaration stubs, with
    # uml:PackageImport and uml:ElementImport entries.
    #
    # Output is deterministic: top-level declarations, constraints,
    # imports and external packages are sorted by identifier, and every
    # xmi:id derives from the declaration identifier. Built with moxml's
    # node API — no hand-serialized XML strings. Remaining expressivity
    # limits are documented in docs/_guides/interop/uml-xmi.adoc.
    class UmlXmi
      XMI_NAMESPACE = "http://www.omg.org/spec/XMI/20131001"
      UML_NAMESPACE = "http://www.omg.org/spec/UML/20161101"
      XMI_VERSION = "2.5.1"

      PRIMITIVE_TYPES = {
        Model::DataTypes::Integer => { key: "integer", name: "Integer" },
        Model::DataTypes::Real => { key: "real", name: "Real" },
        Model::DataTypes::Number => { key: "number", name: "Number" },
        Model::DataTypes::String => { key: "string", name: "String" },
        Model::DataTypes::Boolean => { key: "boolean", name: "Boolean" },
        Model::DataTypes::Logical => { key: "logical", name: "Logical" },
        Model::DataTypes::Binary => { key: "binary", name: "Binary" },
      }.freeze

      AGGREGATE_CLASSES = [
        Model::DataTypes::List,
        Model::DataTypes::Array,
        Model::DataTypes::Set,
        Model::DataTypes::Bag,
      ].freeze

      # -- Structural validation ------------------------------------------

      # Validate an XMI document returned by {.export} (or any document
      # using the same UML/XMI subset): XML well-formedness, namespaces,
      # a single uml:Model, unique xmi:id values, required xmi:type
      # attributes, resolvable IDREFs and non-empty OpaqueExpression
      # bodies/languages.
      #
      # @param xmi [String] XML document
      # @return [Array<String>] errors; empty when valid
      def self.validate(xmi)
        Validator.new.validate(xmi)
      end

      def self.export(schema)
        new(schema).export
      end

      attr_reader :schema

      def initialize(schema)
        @schema = schema
        @formatter = Expressir::Express::Formatter.new(no_remarks: true)
      end

      # The XMI document as an XML String.
      def export
        reset_state
        ctx = Moxml::Context.new
        doc = ctx.create_document
        root = doc.create_element("xmi:XMI")
        root.set_attributes(
          "xmlns:xmi" => XMI_NAMESPACE,
          "xmlns:uml" => UML_NAMESPACE,
          "xmi:version" => XMI_VERSION,
        )
        doc.add_child(root)
        root.add_child(documentation_element(doc))
        model = doc.create_element("uml:Model")
        model.set_attributes(
          "xmi:type" => "uml:Model",
          "xmi:id" => "model-#{schema.id}",
          "name" => schema.id.to_s,
        )
        root.add_child(model)
        build_model_content(doc, model)
        doc.to_xml
      end

      private

      def reset_state
        @generic_types = {}
        @external_stubs = {}
        @external_packages = {}
        @import_aliases = {}
        @import_entries = []
        @used_primitives = nil
        @used_generic_types = nil
        @declarations = nil
      end

      def documentation_element(doc)
        element = doc.create_element("xmi:Documentation")
        element.set_attributes(
          "exporter" => "Expressir",
          "exporterVersion" => Expressir::VERSION.to_s,
        )
        element
      end

      def build_model_content(doc, model)
        register_interface_imports
        precompute_subtype_constraints
        children = used_primitives.map do |primitive|
          primitive_element(doc, primitive)
        end
        children.concat(used_generic_types.map do |id, name|
          generic_type_element(doc, id, name)
        end)
        sorted_types.each do |type|
          children << type_element(doc, type)
          children.concat(select_dependencies(doc, type))
        end
        sorted_entities.each do |entity|
          children << entity_element(doc, entity)
        end
        children << scope_element(doc) if scope_element?
        children.concat(model_constraint_elements(doc))
        children.concat(external_package_elements(doc))
        children.concat(import_elements(doc))
        children.each { |child| model.add_child(child) }
      end

      # ---- declarations -------------------------------------------------

      def sorted_types
        Array(schema.types).sort_by { |type| [type.id.to_s.downcase, type.id.to_s] }
      end

      def sorted_entities
        Array(schema.entities).sort_by do |entity|
          [entity.id.to_s.downcase, entity.id.to_s]
        end
      end

      def sorted_functions
        Array(schema.functions).sort_by do |function|
          [function.id.to_s.downcase, function.id.to_s]
        end
      end

      def sorted_procedures
        Array(schema.procedures).sort_by do |procedure|
          [procedure.id.to_s.downcase, procedure.id.to_s]
        end
      end

      def sorted_rules
        Array(schema.rules).sort_by do |rule|
          [rule.id.to_s.downcase, rule.id.to_s]
        end
      end

      def sorted_constants
        Array(schema.constants).sort_by do |constant|
          [constant.id.to_s.downcase, constant.id.to_s]
        end
      end

      def reference_id(reference)
        value = case reference
                when nil
                  nil
                when Model::References::SimpleReference,
                     Model::DataTypes::EnumerationItem
                  reference.id
                when String, Symbol
                  reference.to_s
                end
        value&.to_s
      end

      # ---- primitives & generic types -----------------------------------

      def used_primitives
        @used_primitives ||= begin
          keys = []
          each_type_expression do |type|
            collect_primitives(type, keys)
          end
          PRIMITIVE_TYPES.values.select do |primitive|
            keys.include?(primitive[:key])
          end
        end
      end

      def used_generic_types
        @used_generic_types ||= begin
          each_type_expression do |type|
            collect_generic_types(type)
          end
          @generic_types.sort_by { |id, _name| id.downcase }
        end
      end

      # Every type expression declared at schema scope: type definitions,
      # entity attributes, function parameters/return type, procedure
      # parameters and schema constants.
      def each_type_expression
        sorted_types.each { |type| yield type.underlying_type }
        sorted_entities.each do |entity|
          entity_attributes(entity).each { |attribute| yield attribute.type }
        end
        sorted_functions.each do |function|
          Array(function.parameters).each { |parameter| yield parameter.type }
          yield function.return_type
        end
        sorted_procedures.each do |procedure|
          Array(procedure.parameters).each { |parameter| yield parameter.type }
        end
        sorted_constants.each { |constant| yield constant.type }
      end

      def collect_primitives(node, keys)
        case node
        when *AGGREGATE_CLASSES
          collect_primitives(node.base_type, keys)
        else
          primitive = PRIMITIVE_TYPES[node.class]
          keys << primitive[:key] if primitive
        end
      end

      def collect_generic_types(node)
        case node
        when *AGGREGATE_CLASSES
          collect_generic_types(node.base_type)
        when Model::DataTypes::Generic, Model::DataTypes::GenericEntity
          generic_type_id(node)
        end
      end

      def primitive_element(doc, primitive)
        packaged_element(doc, "uml:PrimitiveType",
                         "primitive-#{primitive[:key]}", primitive[:name])
      end

      def generic_type_element(doc, id, name)
        packaged_element(doc, "uml:DataType", id, name)
      end

      def generic_type_id(type)
        label = type.id.to_s
        label = nil if label.empty?
        if type.is_a?(Model::DataTypes::GenericEntity)
          base = "generic-entity"
          keyword = "GENERIC_ENTITY"
        else
          base = "generic"
          keyword = "GENERIC"
        end
        id = if label
               "datatype-#{base}-label-#{label.downcase}"
             else
               "datatype-#{base}"
             end
        @generic_types[id] ||= label ? "#{keyword} : #{label}" : keyword
        id
      end

      # ---- types --------------------------------------------------------

      def type_element(doc, type)
        underlying = type.underlying_type
        node = case underlying
               when Model::DataTypes::Enumeration
                 enumeration_element(doc, type, underlying)
               when Model::DataTypes::Select
                 select_element(doc, type, underlying)
               else
                 defined_type_element(doc, type, underlying)
               end
        where_constraint_elements(
          doc, "type-#{type.id}", "type-#{type.id}", type.where_rules
        ).each { |constraint| node.add_child(constraint) }
        node
      end

      def enumeration_element(doc, type, enumeration)
        node = packaged_element(doc, "uml:Enumeration",
                                "type-#{type.id}", type.id)
        enumeration_values(enumeration).each do |value|
          literal = doc.create_element("ownedLiteral")
          literal.set_attributes(
            "xmi:type" => "uml:EnumerationLiteral",
            "xmi:id" => "literal-#{type.id}-#{value}",
            "name" => value.to_s,
          )
          node.add_child(literal)
        end
        node
      end

      def enumeration_values(enumeration, seen = [])
        return [] if enumeration.nil? || seen.include?(enumeration.object_id)

        seen += [enumeration.object_id]
        values = []
        base_type = resolve_reference(enumeration.based_on)
        if base_type&.underlying_type.is_a?(Model::DataTypes::Enumeration)
          values.concat(enumeration_values(base_type.underlying_type, seen))
        end
        values.concat(Array(enumeration.items).filter_map { |item| reference_id(item) })
        values.uniq
      end

      def select_element(doc, type, select)
        node = packaged_element(doc, "uml:DataType",
                                "type-#{type.id}", type.id)
        node.add_child(comment_element(doc, "type-#{type.id}",
                                       select_body(select)))
        node
      end

      def select_body(select)
        header = []
        header << "EXTENSIBLE" if select.extensible
        header << "GENERIC_ENTITY" if select.generic_entity
        header << "SELECT"
        items = select_items(select)
        prefix = header.join(" ")
        items.empty? ? prefix : "#{prefix} (#{items.join(', ')})"
      end

      def select_items(select, seen = [])
        return [] if select.nil? || seen.include?(select.object_id)

        seen += [select.object_id]
        names = []
        base_type = resolve_reference(select.based_on)
        if base_type&.underlying_type.is_a?(Model::DataTypes::Select)
          names.concat(select_items(base_type.underlying_type, seen))
        end
        names.concat(Array(select.items).filter_map { |item| reference_id(item) })
        names.uniq
      end

      # SELECT membership is not a UML relationship type; each resolved
      # member becomes a uml:Dependency from the select data type.
      def select_dependencies(doc, type)
        select = type.underlying_type
        return [] unless select.is_a?(Model::DataTypes::Select)

        select_items(select).filter_map do |item|
          supplier = classifier_reference_id(item)
          next unless supplier

          dependency = doc.create_element("packagedElement")
          dependency.set_attributes(
            "xmi:type" => "uml:Dependency",
            "xmi:id" => "dependency-#{type.id}-#{item}",
            "client" => "type-#{type.id}",
            "supplier" => supplier,
          )
          dependency
        end
      end

      def defined_type_element(doc, type, underlying)
        node = packaged_element(doc, "uml:DataType",
                                "type-#{type.id}", type.id)
        general = aggregate?(underlying) ? nil : classifier_id(underlying)
        if general
          node.add_child(generalization_element(
                           doc, "generalization-type-#{type.id}", general
                         ))
        else
          node.add_child(comment_element(
                           doc, "type-#{type.id}",
                           "Underlying type: #{type_expression(underlying)}"
                         ))
        end
        node
      end

      # ---- entities -----------------------------------------------------

      def entity_element(doc, entity)
        node = packaged_element(doc, "uml:Class",
                                "entity-#{entity.id}", entity.id)
        node.set_attributes("isAbstract" => "true") if entity.abstract
        entity_generalizations(entity).each_with_index do |general, index|
          node.add_child(generalization_element(
                           doc, "generalization-entity-#{entity.id}-#{index}",
                           general
                         ))
        end
        entity_attributes(entity).each do |attribute|
          node.add_child(property_element(doc, entity, attribute))
        end
        entity_constraints(doc, entity).each { |constraint| node.add_child(constraint) }
        node
      end

      def entity_generalizations(entity)
        Array(entity.subtype_of)
          .filter_map { |ref| entity_id_for(ref) }
          .uniq
          .sort_by(&:downcase)
      end

      def entity_constraints(doc, entity)
        constraints = derived_constraint_elements(doc, entity)
        constraints.concat(where_constraint_elements(
                             doc, "entity-#{entity.id}", "entity-#{entity.id}",
                             entity.where_rules
                           ))
        constraints.concat(unique_constraint_elements(doc, entity))
        if entity.supertype_expression
          constraints << supertype_expression_constraint(doc, entity)
        end
        subtype_constraint_elements(doc, entity).each { |c| constraints << c }
        constraints
      end

      def generalization_element(doc, id, general)
        element = doc.create_element("generalization")
        element.set_attributes(
          "xmi:type" => "uml:Generalization",
          "xmi:id" => id,
          "general" => general,
        )
        element
      end

      def entity_id_for(reference)
        name = reference_id(reference)
        return nil if name.nil? || name.empty?

        key = name.downcase
        local = declarations[key]
        return local if local&.start_with?("entity-")

        stub = @import_aliases[key]
        if stub
          return nil if stub[:local]

          return stub[:id] if stub[:xmi_type] == "uml:Class"

          unless stub[:resolved]
            stub[:xmi_type] = "uml:Class"
            return stub[:id]
          end
          return nil
        end

        declaration = resolve_declaration(name)
        owner = owning_schema(declaration)
        return nil unless owner
        return nil if owner.id.to_s.downcase == schema.id.to_s.downcase
        return nil unless declaration.is_a?(Model::Declarations::Entity)

        register_external_stub(owner.id, declaration.id)[:id]
      end

      # The Ruby parse path parks every attribute kind in
      # entity.attributes; the core path fills derived_attributes and
      # inverse_attributes separately. Resolve both layouts to the same
      # explicit-then-derived-then-inverse list.
      def entity_attributes(entity)
        explicit = Array(entity.attributes).select do |attribute|
          attribute.instance_of?(Model::Declarations::Attribute)
        end
        explicit + derived_attributes(entity) + inverse_attributes(entity)
      end

      def derived_attributes(entity)
        own = Array(entity.derived_attributes)
        return own if own.any?

        Array(entity.attributes).grep(Model::Declarations::DerivedAttribute)
      end

      def inverse_attributes(entity)
        own = Array(entity.inverse_attributes)
        return own if own.any?

        Array(entity.attributes).grep(Model::Declarations::InverseAttribute)
      end

      def property_element(doc, entity, attribute)
        id = "attr-#{entity.id}-#{attribute.id}"
        node = doc.create_element("ownedAttribute")
        attributes = {
          "xmi:type" => "uml:Property",
          "xmi:id" => id,
          "name" => attribute.id.to_s,
        }
        type_id = classifier_id(attribute.type)
        attributes["type"] = type_id if type_id
        case attribute_kind(attribute)
        when Model::Declarations::Attribute::DERIVED
          attributes["isDerived"] = "true"
        when Model::Declarations::Attribute::INVERSE
          attributes["isDerived"] = "true"
          attributes["isReadOnly"] = "true"
        end
        if aggregate?(attribute.type)
          attributes.merge!(aggregate_flags(attribute.type))
        end
        node.set_attributes(attributes)
        lower, upper = multiplicity(attribute)
        node.add_child(literal_element(doc, "#{id}-lower", "lowerValue",
                                       "uml:LiteralInteger", lower))
        node.add_child(literal_element(doc, "#{id}-upper", "upperValue",
                                       "uml:LiteralUnlimitedNatural", upper))
        node
      end

      def attribute_kind(attribute)
        if attribute.is_a?(Model::Declarations::InverseAttribute)
          return Model::Declarations::Attribute::INVERSE
        end
        if attribute.is_a?(Model::Declarations::DerivedAttribute)
          return Model::Declarations::Attribute::DERIVED
        end

        kind = attribute.kind.to_s
        kind.empty? ? Model::Declarations::Attribute::EXPLICIT : kind
      end

      def multiplicity(attribute)
        type = attribute.type
        if aggregate?(type)
          lower = attribute.optional ? 0 : bound_value(type.bound1)
          lower = 0 if lower.nil?
          upper = bound_value(type.bound2)
          upper = "*" if upper.nil?
          [lower, upper]
        else
          attribute.optional ? [0, 1] : [1, 1]
        end
      end

      def parameter_bounds(type)
        lower = bound_value(type.bound1)
        lower = 0 if lower.nil?
        upper = bound_value(type.bound2)
        upper = "*" if upper.nil?
        [lower, upper]
      end

      def bound_value(bound)
        return nil unless bound.is_a?(Model::Literals::Integer)

        bound.value.to_i
      end

      def aggregate_flags(type)
        case type
        when Model::DataTypes::List
          { "isOrdered" => "true",
            "isUnique" => (type.unique ? "true" : "false") }
        when Model::DataTypes::Array
          { "isOrdered" => "true", "isUnique" => "true" }
        when Model::DataTypes::Set
          { "isOrdered" => "false", "isUnique" => "true" }
        when Model::DataTypes::Bag
          { "isOrdered" => "false", "isUnique" => "false" }
        end
      end

      def literal_element(doc, id, tag, xmi_type, value)
        element = doc.create_element(tag)
        element.set_attributes(
          "xmi:type" => xmi_type,
          "xmi:id" => id,
          "value" => value.to_s,
        )
        element
      end

      # ---- constraints --------------------------------------------------

      # A uml:Constraint owned by a Namespace (class, data type or model)
      # with a uml:OpaqueExpression specification carrying the EXPRESS
      # text as body (language="EXPRESS").
      def constraint_element(doc, id:, body:, constrained: [], name: nil,
                             language: "EXPRESS")
        element = doc.create_element("ownedRule")
        attributes = {
          "xmi:type" => "uml:Constraint",
          "xmi:id" => id,
        }
        attributes["name"] = name.to_s unless name.nil? || name.to_s.empty?
        element.set_attributes(attributes)
        Array(constrained).compact.each do |target|
          reference = doc.create_element("constrainedElement")
          reference.set_attributes("xmi:idref" => target)
          element.add_child(reference)
        end
        specification = doc.create_element("specification")
        specification.set_attributes(
          "xmi:type" => "uml:OpaqueExpression",
          "xmi:id" => "#{id}-specification",
        )
        specification.add_child(text_element(doc, "body", body.to_s))
        specification.add_child(text_element(doc, "language", language))
        element.add_child(specification)
        element
      end

      def text_element(doc, tag, text)
        element = doc.create_element(tag)
        element.add_child(doc.create_text(text.to_s))
        element
      end

      def sorted_rule_list(rules)
        Array(rules).each_with_index.sort_by do |rule, index|
          [rule.id.nil? ? 1 : 0, rule.id.to_s.downcase, index]
        end.map(&:first)
      end

      def rule_key(rule, index)
        identifier = rule.id.to_s
        identifier.empty? ? "unnamed-#{index + 1}" : identifier
      end

      def format_node(node)
        return "" if node.nil?

        @formatter.format(node).to_s.strip
      end

      def where_constraint_elements(doc, owner_xmi_id, owner_key, rules)
        sorted_rule_list(rules).each_with_index.map do |rule, index|
          key = rule_key(rule, index)
          constraint_element(
            doc,
            id: "constraint-where-#{owner_key}-#{key}",
            name: rule.id,
            body: format_node(rule.expression),
            constrained: [owner_xmi_id],
          )
        end
      end

      def unique_constraint_elements(doc, entity)
        sorted_rule_list(entity.unique_rules).each_with_index.map do |rule, index|
          key = rule_key(rule, index)
          attributes = Array(rule.attributes).filter_map do |attribute|
            text = format_node(attribute)
            text.empty? ? reference_id(attribute) : text
          end.join(", ")
          constraint_element(
            doc,
            id: "constraint-unique-#{entity.id}-#{key}",
            name: rule.id,
            body: "UNIQUE (#{attributes})",
            constrained: ["entity-#{entity.id}"],
          )
        end
      end

      def derived_constraint_elements(doc, entity)
        derived_attributes(entity)
          .select(&:expression)
          .sort_by { |attribute| attribute.id.to_s.downcase }
          .map do |attribute|
          constraint_element(
            doc,
            id: "constraint-derive-#{entity.id}-#{attribute.id}",
            name: "derive-#{attribute.id}",
            body: "#{attribute.id} := #{format_node(attribute.expression)}",
            constrained: ["attr-#{entity.id}-#{attribute.id}"],
          )
        end
      end

      def supertype_expression_constraint(doc, entity)
        body = "SUPERTYPE OF (#{format_node(entity.supertype_expression)})"
        constraint_element(
          doc,
          id: "constraint-supertypes-#{entity.id}",
          name: "SUPERTYPE OF",
          body: body,
          constrained: ["entity-#{entity.id}"],
        )
      end

      def precompute_subtype_constraints
        @subtype_constraint_buckets = Hash.new { |hash, key| hash[key] = [] }
        @unresolved_subtype_constraints = []
        Array(schema.subtype_constraints)
          .sort_by { |constraint| constraint.id.to_s.downcase }
          .each do |constraint|
            target = entity_id_for(constraint.applies_to)
            entry = { constraint: constraint, target: target }
            if target&.start_with?("entity-")
              @subtype_constraint_buckets[target] << entry
            else
              @unresolved_subtype_constraints << entry
            end
          end
      end

      def subtype_constraint_elements(doc, entity)
        entries = @subtype_constraint_buckets["entity-#{entity.id}"]
        entries.map do |entry|
          subtype_constraint_element(doc, entry[:constraint], entry[:target])
        end
      end

      def model_constraint_elements(doc)
        @unresolved_subtype_constraints.map do |entry|
          subtype_constraint_element(doc, entry[:constraint], entry[:target])
        end
      end

      def subtype_constraint_element(doc, constraint, owner_xmi_id)
        body = subtype_constraint_body(constraint)
        body = format_node(constraint) if body.empty?
        constraint_element(
          doc,
          id: "constraint-subtype-#{constraint.id || 'unnamed'}",
          name: constraint.id,
          body: body,
          constrained: owner_xmi_id ? [owner_xmi_id] : [],
        )
      end

      def subtype_constraint_body(constraint)
        lines = []
        lines << "ABSTRACT SUPERTYPE;" if constraint.abstract
        total_over = Array(constraint.total_over).filter_map do |reference|
          reference_id(reference)
        end
        unless total_over.empty?
          lines << "TOTAL_OVER (#{total_over.join(', ')});"
        end
        if constraint.supertype_expression
          expression = format_node(constraint.supertype_expression)
          lines << "#{expression};" unless expression.empty?
        end
        lines.join("\n")
      end

      # ---- schema scope: functions, procedures, rules, constants -------

      def scope_element?
        !sorted_functions.empty? || !sorted_procedures.empty? ||
          !sorted_rules.empty? || !sorted_constants.empty?
      end

      def scope_element(doc)
        owner_id = "scope-#{schema.id}"
        node = packaged_element(doc, "uml:Class", owner_id,
                                "#{schema.id}_scope")
        node.set_attributes("isAbstract" => "true")
        node.add_child(comment_element(
                         doc, owner_id,
                         "EXPRESS schema-level functions, procedures, rules and constants"
                       ))
        sorted_constants.each do |constant|
          node.add_child(constant_element(doc, constant))
        end
        sorted_functions.each do |function|
          node.add_child(operation_element(doc, "function", function))
        end
        sorted_procedures.each do |procedure|
          node.add_child(operation_element(doc, "procedure", procedure))
        end
        sorted_rules.each do |rule|
          node.add_child(operation_element(doc, "rule", rule))
        end
        rule_constraint_elements(doc).each { |constraint| node.add_child(constraint) }
        node
      end

      def rule_constraint_elements(doc)
        sorted_rules.flat_map do |rule|
          where_constraint_elements(
            doc, "rule-#{rule.id}", "rule-#{rule.id}", rule.where_rules
          )
        end
      end

      def constant_element(doc, constant)
        id = "constant-#{constant.id}"
        node = doc.create_element("ownedAttribute")
        attributes = {
          "xmi:type" => "uml:Property",
          "xmi:id" => id,
          "name" => constant.id.to_s,
          "isReadOnly" => "true",
          "isStatic" => "true",
        }.merge(parameter_type_attributes(constant.type))
        node.set_attributes(attributes)
        if aggregate?(constant.type)
          lower, upper = parameter_bounds(constant.type)
          node.add_child(literal_element(doc, "#{id}-lower", "lowerValue",
                                         "uml:LiteralInteger", lower))
          node.add_child(literal_element(doc, "#{id}-upper", "upperValue",
                                         "uml:LiteralUnlimitedNatural", upper))
        end
        if constant.expression
          default = doc.create_element("defaultValue")
          default.set_attributes(
            "xmi:type" => "uml:OpaqueExpression",
            "xmi:id" => "#{id}-default",
          )
          default.add_child(text_element(doc, "body",
                                         format_node(constant.expression)))
          default.add_child(text_element(doc, "language", "EXPRESS"))
          node.add_child(default)
        end
        node
      end

      def operation_element(doc, kind, declaration)
        id = "#{kind}-#{declaration.id}"
        node = doc.create_element("ownedOperation")
        attributes = {
          "xmi:type" => "uml:Operation",
          "xmi:id" => id,
          "name" => declaration.id.to_s,
          "isStatic" => "true",
        }
        attributes["isQuery"] = "true" if kind == "function"
        node.set_attributes(attributes)
        if kind != "rule"
          Array(declaration.parameters).each do |parameter|
            node.add_child(parameter_element(doc, id, parameter))
          end
        end
        if kind == "function" && declaration.return_type
          node.add_child(return_parameter_element(doc, id, declaration.return_type))
        end
        body = format_node(declaration)
        node.add_child(comment_element(doc, id, body)) unless body.empty?
        node
      end

      def parameter_element(doc, owner_id, parameter)
        id = "parameter-#{owner_id}-#{parameter.id}"
        attributes = {
          "xmi:type" => "uml:Parameter",
          "xmi:id" => id,
          "name" => parameter.id.to_s,
          "direction" => parameter.var ? "inout" : "in",
        }.merge(parameter_type_attributes(parameter.type))
        node = doc.create_element("ownedParameter")
        node.set_attributes(attributes)
        add_parameter_multiplicity(doc, node, id, parameter.type)
        node
      end

      def return_parameter_element(doc, owner_id, type)
        id = "parameter-#{owner_id}-return"
        attributes = {
          "xmi:type" => "uml:Parameter",
          "xmi:id" => id,
          "direction" => "return",
        }.merge(parameter_type_attributes(type))
        node = doc.create_element("ownedParameter")
        node.set_attributes(attributes)
        add_parameter_multiplicity(doc, node, id, type)
        node
      end

      def parameter_type_attributes(type)
        attributes = {}
        type_id = classifier_id(type)
        attributes["type"] = type_id if type_id
        attributes.merge!(aggregate_flags(type)) if aggregate?(type)
        attributes
      end

      def add_parameter_multiplicity(doc, node, id, type)
        return unless aggregate?(type)

        lower, upper = parameter_bounds(type)
        node.add_child(literal_element(doc, "#{id}-lower", "lowerValue",
                                       "uml:LiteralInteger", lower))
        node.add_child(literal_element(doc, "#{id}-upper", "upperValue",
                                       "uml:LiteralUnlimitedNatural", upper))
      end

      # ---- cross-schema imports -----------------------------------------

      def register_interface_imports
        @import_entries = Array(schema.interfaces).filter_map do |interface|
          schema_ref = reference_id(interface.schema).to_s
          next if schema_ref.empty?

          schema_name = canonical_schema_name(schema_ref)
          next if schema_name.downcase == schema.id.to_s.downcase

          kind = interface.kind.to_s.upcase
          register_external_package(schema_name)
          items = Array(interface.items).map do |item|
            original = reference_id(item.ref).to_s
            local = if item.id.nil? || item.id.to_s.empty?
                      original
                    else
                      item.id.to_s
                    end
            stub = register_external_stub(schema_ref, original)
            @import_aliases[local.downcase] = stub
            {
              local: local,
              original: stub[:original],
              stub_id: stub[:id],
              id: "element-import-#{kind.downcase}-#{schema_name}-#{local}",
            }
          end
          {
            kind: kind,
            schema: schema_name,
            package_id: "package-#{schema_name}",
            package_import_id: "package-import-#{kind.downcase}-#{schema_name}",
            items: items,
          }
        end
      end

      def canonical_schema_name(reference)
        foreign = foreign_schema(reference)
        return foreign.id.to_s if foreign

        reference.to_s.downcase
      end

      def foreign_schema(name)
        key = name.to_s.downcase
        return nil if key.empty?

        container = schema.parent
        visited = {}.compare_by_identity
        while container && !visited[container]
          visited[container] = true
          schemas = case container
                    when Model::ExpFile, Model::Repository
                      Array(container.schemas)
                    else
                      []
                    end
          found = schemas.find { |item| item.id.to_s.downcase == key }
          return found if found

          container = container.is_a?(Model::ModelElement) ? container.parent : nil
        end
        nil
      end

      def register_external_package(name)
        key = name.to_s.downcase
        @external_packages[key] ||= {
          name: name.to_s,
          id: "package-#{name}",
          stubs: [],
        }
      end

      def register_external_stub(schema_ref, original)
        schema_name = canonical_schema_name(schema_ref)
        foreign = foreign_schema(schema_ref)
        declaration = find_foreign_declaration(foreign, original)
        original_name = declaration&.id ? declaration.id.to_s : original.to_s
        if schema_name.downcase == schema.id.to_s.downcase
          local_id = declarations[original_name.downcase]
          if local_id
            return {
              schema: schema_name,
              original: original_name,
              id: local_id,
              xmi_type: nil,
              local: true,
              resolved: true,
            }
          end
        end
        key = [schema_name.downcase, original_name.downcase]
        existing = @external_stubs[key]
        return existing if existing

        stub = {
          schema: schema_name,
          original: original_name,
          id: "external-#{schema_name}-#{original_name}",
          xmi_type: external_xmi_type(declaration),
          abstract: declaration.is_a?(Model::Declarations::Entity) &&
            declaration.abstract == true,
          resolved: !declaration.nil?,
          local: false,
        }
        @external_stubs[key] = stub
        register_external_package(schema_name)[:stubs] << stub
        stub
      end

      def find_foreign_declaration(foreign, name)
        return nil unless foreign

        key = name.to_s.downcase
        declarations_of(foreign).each do |declaration|
          return declaration if declaration.id.to_s.downcase == key
        end
        foreign.find(name)
      rescue StandardError
        nil
      end

      def declarations_of(foreign)
        [
          *Array(foreign.types),
          *Array(foreign.entities),
          *Array(foreign.functions),
          *Array(foreign.procedures),
          *Array(foreign.rules),
          *Array(foreign.constants),
        ]
      end

      def external_xmi_type(declaration)
        case declaration
        when Model::Declarations::Entity then "uml:Class"
        else "uml:DataType"
        end
      end

      def external_package_elements(doc)
        @external_packages.values
          .sort_by { |package| package[:name].downcase }
          .map do |package|
          node = packaged_element(doc, "uml:Package",
                                  package[:id], package[:name])
          package[:stubs]
            .sort_by { |stub| stub[:original].downcase }
            .each { |stub| node.add_child(external_stub_element(doc, stub)) }
          node
        end
      end

      def external_stub_element(doc, stub)
        node = packaged_element(doc, stub[:xmi_type], stub[:id],
                                stub[:original])
        if stub[:xmi_type] == "uml:Class" && stub[:abstract]
          node.set_attributes("isAbstract" => "true")
        end
        body = if stub[:resolved]
                 "External declaration #{stub[:original]} " \
                   "from schema #{stub[:schema]}"
               else
                 "Unresolved external declaration #{stub[:original]} " \
                   "from schema #{stub[:schema]}"
               end
        node.add_child(comment_element(doc, stub[:id], body))
        node
      end

      def import_elements(doc)
        package_imports = {}
        element_imports = {}
        @import_entries.each do |entry|
          package_imports[entry[:package_import_id]] ||= package_import_element(
            doc, entry
          )
          entry[:items].each do |item|
            element_imports[item[:id]] ||= element_import_element(doc, item)
          end
        end
        package_imports.keys.sort.map { |key| package_imports[key] } +
          element_imports.keys.sort.map { |key| element_imports[key] }
      end

      def package_import_element(doc, entry)
        element = doc.create_element("packageImport")
        element.set_attributes(
          "xmi:type" => "uml:PackageImport",
          "xmi:id" => entry[:package_import_id],
          "importedPackage" => entry[:package_id],
          "visibility" => entry[:kind] == "USE" ? "public" : "private",
        )
        element
      end

      def element_import_element(doc, item)
        attributes = {
          "xmi:type" => "uml:ElementImport",
          "xmi:id" => item[:id],
          "importedElement" => item[:stub_id],
          "visibility" => "public",
        }
        unless item[:local].downcase == item[:original].downcase
          attributes["alias"] = item[:local]
        end
        element = doc.create_element("elementImport")
        element.set_attributes(attributes)
        element
      end

      # ---- shared -------------------------------------------------------

      def packaged_element(doc, xmi_type, id, name)
        element = doc.create_element("packagedElement")
        element.set_attributes(
          "xmi:type" => xmi_type,
          "xmi:id" => id,
          "name" => name.to_s,
        )
        element
      end

      def comment_element(doc, owner_id, body)
        element = doc.create_element("ownedComment")
        element.set_attributes(
          "xmi:type" => "uml:Comment",
          "xmi:id" => "comment-#{owner_id}",
          "body" => body,
        )
        element
      end

      # Classifier xmi:id for an attribute or underlying type: named
      # declarations resolve through the schema map; built-in types
      # resolve to their uml:PrimitiveType; GENERIC/GENERIC_ENTITY
      # resolve to their generic data type; aggregate element types
      # resolve recursively (nested aggregates collapse to the element
      # classifier — a documented loss).
      def classifier_id(type)
        node = type
        loop do
          case node
          when *AGGREGATE_CLASSES
            node = node.base_type
          when Model::References::SimpleReference
            return classifier_reference_id(node.id)
          when Model::DataTypes::Generic, Model::DataTypes::GenericEntity
            return generic_type_id(node)
          else
            primitive = PRIMITIVE_TYPES[node.class]
            return primitive ? "primitive-#{primitive[:key]}" : nil
          end
        end
      end

      def classifier_reference_id(name)
        key = name.to_s.downcase
        local = declarations[key]
        return local if local

        stub = @import_aliases[key]
        return stub[:id] if stub

        declaration = resolve_declaration(name)
        owner = owning_schema(declaration)
        if owner && owner.id.to_s.downcase != schema.id.to_s.downcase
          return register_external_stub(owner.id, declaration.id)[:id]
        end

        nil
      end

      def resolve_declaration(name)
        schema.find(name)
      rescue StandardError
        nil
      end

      def owning_schema(declaration)
        return nil unless declaration.is_a?(Model::ModelElement)

        current = declaration.parent
        while current && !current.is_a?(Model::Declarations::Schema)
          current = current.is_a?(Model::ModelElement) ? current.parent : nil
        end
        current
      end

      def aggregate?(type)
        type.is_a?(Model::DataTypes::List) ||
          type.is_a?(Model::DataTypes::Array) ||
          type.is_a?(Model::DataTypes::Set) ||
          type.is_a?(Model::DataTypes::Bag)
      end

      def type_expression(type)
        case type
        when nil
          "?"
        when Model::References::SimpleReference
          type.id.to_s
        when Model::DataTypes::Generic
          type.id ? "GENERIC : #{type.id}" : "GENERIC"
        when Model::DataTypes::GenericEntity
          type.id ? "GENERIC_ENTITY : #{type.id}" : "GENERIC_ENTITY"
        when *AGGREGATE_CLASSES
          name = type.class.name.split("::").last.upcase
          bounds = "[#{bound_expression(type.bound1)}:" \
                   "#{bound_expression(type.bound2)}]"
          "#{name} #{bounds} OF #{type_expression(type.base_type)}"
        else
          primitive = PRIMITIVE_TYPES[type.class]
          if primitive
            primitive[:name].upcase
          else
            type.class.name.split("::").last.upcase
          end
        end
      end

      def bound_expression(bound)
        bound.is_a?(Model::Literals::Integer) ? bound.value.to_s : "?"
      end

      # id(downcase) → xmi:id for every declaration in this schema.
      def declarations
        @declarations ||= begin
          map = {}
          Array(schema.types).each do |type|
            map[type.id.to_s.downcase] = "type-#{type.id}"
          end
          Array(schema.entities).each do |entity|
            map[entity.id.to_s.downcase] = "entity-#{entity.id}"
          end
          map
        end
      end

      def resolve_reference(reference)
        name = reference_id(reference)
        return nil if name.nil? || name.empty?

        schema.find(name)
      rescue StandardError
        nil
      end

      # Structural validator for the emitted XMI subset.
      class Validator
        TYPED_ELEMENTS = %w[
          Model packagedElement ownedRule ownedComment ownedAttribute
          ownedOperation ownedParameter generalization ownedLiteral
          specification lowerValue upperValue packageImport elementImport
        ].freeze

        REFERENCE_ATTRIBUTES = %w[
          general client supplier importedElement importedPackage idref
        ].freeze

        # @param xml [String]
        # @return [Array<String>]
        def validate(xml)
          errors = []
          document = Moxml::Context.new.parse(xml)
          check_namespaces(xml, errors)
          root = document.root
          unless local_name(root) == "XMI"
            errors << "root element must be xmi:XMI"
          end
          version = attribute(root, "version")
          unless version == XMI_VERSION
            errors << "root xmi:version must be #{XMI_VERSION}, got #{version.inspect}"
          end
          models = element_children(root).select do |node|
            local_name(node) == "Model"
          end
          unless models.length == 1
            errors << "expected exactly one uml:Model, found #{models.length}"
          end
          nodes = [root, *descendants(root)]
          ids = collect_ids(nodes, errors)
          nodes.each { |node| check_node(node, ids, errors) }
          errors
        rescue Moxml::ParseError => e
          errors << "malformed XML: #{e.message}"
          errors
        end

        private

        def check_namespaces(xml, errors)
          {
            "xmlns:xmi" => XMI_NAMESPACE,
            "xmlns:uml" => UML_NAMESPACE,
          }.each do |attribute_name, uri|
            pattern = /#{Regexp.escape(attribute_name)}\s*=\s*["']#{Regexp.escape(uri)}["']/
            next if xml.match?(pattern)

            errors << "missing or wrong #{attribute_name} declaration"
          end
        end

        def collect_ids(nodes, errors)
          ids = {}
          nodes.each do |node|
            name = local_name(node)
            id = attribute(node, "id")
            if TYPED_ELEMENTS.include?(name) && (id.nil? || id.empty?)
              errors << "#{name} is missing xmi:id"
            end
            next if id.nil? || id.empty?

            errors << "duplicate xmi:id #{id}" if ids.key?(id)
            ids[id] = node
          end
          ids
        end

        def check_node(node, ids, errors)
          name = local_name(node)
          id = attribute(node, "id")
          type = xmi_type(node)
          if TYPED_ELEMENTS.include?(name) &&
              (type.nil? || !type.start_with?("uml:"))
            errors << "#{name} #{id} is missing a uml: xmi:type"
          end
          node.attributes.each do |attr|
            attr_name = local_name(attr.name)
            value = attr.value.to_s
            if attr_name == "type" && !value.start_with?("uml:")
              check_reference(name, id, value, ids, errors)
            elsif REFERENCE_ATTRIBUTES.include?(attr_name)
              value.split(/\s+/).reject(&:empty?).each do |reference|
                check_reference(name, id, reference, ids, errors)
              end
            end
          end
          return unless type == "uml:OpaqueExpression"

          body = child_text(node, "body") || attribute(node, "body")
          language = child_text(node, "language") || attribute(node, "language")
          if body.to_s.empty?
            errors << "OpaqueExpression #{id} has no body"
          end
          if language.to_s.empty?
            errors << "OpaqueExpression #{id} has no language"
          end
        end

        def check_reference(name, id, reference, ids, errors)
          return if ids.key?(reference)

          errors << "#{name} #{id} references missing xmi:id #{reference}"
        end

        def xmi_type(node)
          node.attributes.map { |attr| attr.value.to_s }
            .find { |value| value.start_with?("uml:") }
        end

        def attribute(node, name)
          match = node.attributes.find do |attr|
            local_name(attr.name) == name
          end
          match&.value&.to_s
        end

        def child_text(node, name)
          child = element_children(node).find do |child_node|
            local_name(child_node) == name
          end
          child&.text
        end

        def element_children(node)
          node.children.grep(Moxml::Element)
        end

        def descendants(node, collected = [])
          element_children(node).each do |child|
            collected << child
            descendants(child, collected)
          end
          collected
        end

        def local_name(node)
          value = node.is_a?(Moxml::Element) ? node.name : node
          value.to_s.split(":").last
        end
      end
    end
  end
end
