# frozen_string_literal: true

require "moxml"

module Expressir
  module Interop
    # UML 2.5.1 / XMI 2.5.1 export of an EXPRESS schema (expressir#1007).
    # Entities become uml:Class packaged elements; SUBTYPE OF becomes a
    # uml:Generalization; explicit attributes become uml:Property with
    # a type IDREF and lower/upper multiplicity (OPTIONAL → 0..1,
    # aggregates → declared bounds, * for unbounded); DERIVE and INVERSE
    # attributes become derived properties; ENUMERATION becomes
    # uml:Enumeration with owned literals; SELECT becomes a uml:DataType
    # documenting its members and a uml:Dependency per resolved member;
    # defined types become uml:DataType generalizing their underlying
    # classifier; built-in types become uml:PrimitiveType elements.
    # Built with moxml's node API — no hand-serialized XML strings.
    # Documented scope limits: WHERE/UNIQUE rules, derived expressions,
    # subtype constraints, functions, rules and procedures are not
    # exported, and cross-schema references (USE FROM) are dropped.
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

      def self.export(schema)
        new(schema).export
      end

      attr_reader :schema

      def initialize(schema)
        @schema = schema
      end

      # The XMI document as an XML String.
      def export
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

      def documentation_element(doc)
        element = doc.create_element("xmi:Documentation")
        element.set_attributes(
          "exporter" => "Expressir",
          "exporterVersion" => Expressir::VERSION.to_s,
        )
        element
      end

      def build_model_content(doc, model)
        used_primitives.each do |primitive|
          model.add_child(primitive_element(doc, primitive))
        end
        Array(schema.types).each do |type|
          model.add_child(type_element(doc, type))
          select_dependencies(doc, type).each { |dep| model.add_child(dep) }
        end
        Array(schema.entities).each do |entity|
          model.add_child(entity_element(doc, entity))
        end
      end

      # ---- primitives ----

      def used_primitives
        @used_primitives ||= begin
          keys = []
          Array(schema.types).each do |type|
            collect_primitives(type.underlying_type, keys)
          end
          Array(schema.entities).each do |entity|
            entity_attributes(entity).each do |attribute|
              collect_primitives(attribute.type, keys)
            end
          end
          PRIMITIVE_TYPES.values.select { |primitive| keys.include?(primitive[:key]) }
        end
      end

      def collect_primitives(node, keys)
        case node
        when Model::DataTypes::List, Model::DataTypes::Array,
             Model::DataTypes::Set, Model::DataTypes::Bag
          collect_primitives(node.base_type, keys)
        else
          primitive = PRIMITIVE_TYPES[node.class]
          keys << primitive[:key] if primitive
        end
      end

      def primitive_element(doc, primitive)
        packaged_element(doc, "uml:PrimitiveType",
                         "primitive-#{primitive[:key]}", primitive[:name])
      end

      # ---- types ----

      def type_element(doc, type)
        underlying = type.underlying_type
        case underlying
        when Model::DataTypes::Enumeration
          enumeration_element(doc, type, underlying)
        when Model::DataTypes::Select
          select_element(doc, type, underlying)
        else
          defined_type_element(doc, type, underlying)
        end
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
        values.concat(Array(enumeration.items).filter_map(&:id))
        values.uniq
      end

      def select_element(doc, type, select)
        node = packaged_element(doc, "uml:DataType",
                                "type-#{type.id}", type.id)
        node.add_child(comment_element(doc, "type-#{type.id}",
                                       "SELECT (#{select_items(select).join(', ')})"))
        node
      end

      def select_items(select, seen = [])
        return [] if select.nil? || seen.include?(select.object_id)

        seen += [select.object_id]
        names = []
        base_type = resolve_reference(select.based_on)
        if base_type&.underlying_type.is_a?(Model::DataTypes::Select)
          names.concat(select_items(base_type.underlying_type, seen))
        end
        names.concat(Array(select.items).filter_map do |item|
          item.respond_to?(:id) ? item.id : item
        end)
        names.uniq
      end

      # SELECT membership is not a UML relationship type; each resolved
      # member becomes a uml:Dependency from the select data type.
      def select_dependencies(doc, type)
        select = type.underlying_type
        return [] unless select.is_a?(Model::DataTypes::Select)

        select_items(select).filter_map do |item|
          supplier = declarations[item.to_s.downcase]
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

      # ---- entities ----

      def entity_element(doc, entity)
        node = packaged_element(doc, "uml:Class",
                                "entity-#{entity.id}", entity.id)
        node.set_attributes("isAbstract" => "true") if entity.abstract
        Array(entity.subtype_of).each_with_index do |ref, index|
          general = entity_id_for(ref)
          next unless general

          node.add_child(generalization_element(
                           doc, "generalization-entity-#{entity.id}-#{index}",
                           general
                         ))
        end
        entity_attributes(entity).each do |attribute|
          node.add_child(property_element(doc, entity, attribute))
        end
        node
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
        id = reference.respond_to?(:id) ? reference.id : reference
        target = declarations[id.to_s.downcase]
        target&.start_with?("entity-") ? target : nil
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

      # ---- shared ----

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
      # resolve to their uml:PrimitiveType; aggregate element types
      # resolve recursively (nested aggregates collapse to the element
      # classifier — a documented loss).
      def classifier_id(type)
        node = type
        loop do
          case node
          when Model::DataTypes::List, Model::DataTypes::Array,
               Model::DataTypes::Set, Model::DataTypes::Bag
            node = node.base_type
          when Model::References::SimpleReference
            return declarations[node.id.to_s.downcase]
          else
            primitive = PRIMITIVE_TYPES[node.class]
            return primitive ? "primitive-#{primitive[:key]}" : nil
          end
        end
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
        when Model::DataTypes::List, Model::DataTypes::Array,
             Model::DataTypes::Set, Model::DataTypes::Bag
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
        return nil unless reference.respond_to?(:id) && reference.id

        schema.find(reference.id)
      rescue StandardError
        nil
      end
    end
  end
end
