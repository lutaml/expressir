# frozen_string_literal: true

module Expressir
  module P28
    # The default-binding derived XML schema (TODO.p28/03): an EXPRESS
    # schema rendered per ISO 10303-28:2007 clause 7 so that clause 9
    # instance documents (P28::Uos.emit) validate against it.
    #
    # Normative anchors, per rule:
    # - 7.7/7.7.3: one xs:schema with targetNamespace; xmlns for the
    #   target namespace, xs and the Base XML Schema; if present,
    #   elementFormDefault/attributeFormDefault shall be "unqualified"
    #   — which is what makes the clause 9 instance shape (qualified
    #   instance elements, unqualified accessors) validate.
    # - 7.7.4: xs:import for the Base XML Schema (exp:) and for each
    #   interfaced schema.
    # - 7.1.2: identifiers map with the initial letter upper case and
    #   all other letters lower case.
    # - 7.2: BINARY → exp:hexBinary (base-schema complexType with
    #   extraBits), the other simple types per 7.2.1.
    # - 7.3: defined types → named simpleType/complexType per the
    #   underlying type; enumerations keep their EXPRESS item texts.
    # - 7.6.2: explicit attributes only — DERIVEd and INVERSE
    #   attributes are not mapped.
    # - 7.6.4: the entity complexType extends exp:Entity, holds the
    #   accessor declarations of the whole supertype closure (union,
    #   redeclarations winning) inside xs:all, and is abstract when
    #   the entity is ABSTRACT.
    # - 7.6.5/7.5.3: one global instance element per entity, in the
    #   substitution group headed by exp:Entity.
    # - 7.8: a context-schema specific uos element declaration.
    #
    # v1 boundary, stated: constrained widths/precisions do not emit
    # facet restrictions; SELECT accessors map their declared members
    # as a choice (the full 7.4 select machinery, including
    # extensible-select fallbacks, is future work); cross-schema
    # supertypes raise rather than silently dropping attributes.
    module Xsd
      XS = "http://www.w3.org/2001/XMLSchema"

      module_function

      # The Base XML Schema (annex C) components the default binding
      # relies on, emitted from the normative snippets in clause 7
      # (7.5.3.1 exp:Entity, 7.2.1.1 exp:hexBinary) and the logical
      # value domain of 9.5.4.
      def base_schema
        <<~XSD
          <xs:schema xmlns:xs="#{XS}"
                     targetNamespace="#{COMMON_NS}"
                     xmlns:exp="#{COMMON_NS}"
                     elementFormDefault="qualified"
                     attributeFormDefault="unqualified">
            <xs:attributeGroup name="instanceAttributes">
              <xs:attribute name="id" type="xs:ID" use="optional"/>
            </xs:attributeGroup>
            <xs:complexType name="Entity" abstract="true">
              <xs:attribute name="href" type="xs:anyURI" use="optional"/>
              <xs:attribute name="ref" type="xs:IDREF" use="optional"/>
              <xs:attribute name="proxy" type="xs:IDREF" use="optional"/>
              <xs:attribute name="edo" type="xs:anyURI" use="optional"/>
              <xs:attributeGroup ref="exp:instanceAttributes"/>
            </xs:complexType>
            <xs:element name="Entity" type="exp:Entity" abstract="true"/>
            <xs:complexType name="hexBinary">
              <xs:simpleContent>
                <xs:extension base="xs:hexBinary">
                  <xs:attribute name="extraBits" type="xs:integer"
                                use="optional"/>
                </xs:extension>
              </xs:simpleContent>
            </xs:complexType>
            <xs:complexType name="base64Binary">
              <xs:simpleContent>
                <xs:extension base="xs:base64Binary">
                  <xs:attribute name="extraBits" type="xs:integer"
                                use="optional"/>
                </xs:extension>
              </xs:simpleContent>
            </xs:complexType>
            <xs:element name="boolean-wrapper" nillable="true">
              <xs:complexType>
                <xs:simpleContent>
                  <xs:extension base="xs:boolean">
                    <xs:attributeGroup ref="exp:instanceAttributes"/>
                  </xs:extension>
                </xs:simpleContent>
              </xs:complexType>
            </xs:element>
            <xs:element name="logical-wrapper" nillable="true">
              <xs:complexType>
                <xs:simpleContent>
                  <xs:extension base="exp:logical">
                    <xs:attributeGroup ref="exp:instanceAttributes"/>
                  </xs:extension>
                </xs:simpleContent>
              </xs:complexType>
            </xs:element>
            <xs:element name="long-wrapper" nillable="true">
              <xs:complexType>
                <xs:simpleContent>
                  <xs:extension base="xs:integer">
                    <xs:attributeGroup ref="exp:instanceAttributes"/>
                  </xs:extension>
                </xs:simpleContent>
              </xs:complexType>
            </xs:element>
            <xs:element name="integer-wrapper" nillable="true">
              <xs:complexType>
                <xs:simpleContent>
                  <xs:extension base="xs:integer">
                    <xs:attributeGroup ref="exp:instanceAttributes"/>
                  </xs:extension>
                </xs:simpleContent>
              </xs:complexType>
            </xs:element>
            <xs:element name="double-wrapper" nillable="true">
              <xs:complexType>
                <xs:simpleContent>
                  <xs:extension base="xs:double">
                    <xs:attributeGroup ref="exp:instanceAttributes"/>
                  </xs:extension>
                </xs:simpleContent>
              </xs:complexType>
            </xs:element>
            <xs:element name="decimal-wrapper" nillable="true">
              <xs:complexType>
                <xs:simpleContent>
                  <xs:extension base="xs:decimal">
                    <xs:attributeGroup ref="exp:instanceAttributes"/>
                  </xs:extension>
                </xs:simpleContent>
              </xs:complexType>
            </xs:element>
            <xs:element name="string-wrapper" nillable="true">
              <xs:complexType>
                <xs:simpleContent>
                  <xs:extension base="xs:string">
                    <xs:attributeGroup ref="exp:instanceAttributes"/>
                  </xs:extension>
                </xs:simpleContent>
              </xs:complexType>
            </xs:element>
            <xs:element name="generalString-wrapper" nillable="true">
              <xs:complexType>
                <xs:simpleContent>
                  <xs:extension base="xs:string">
                    <xs:attributeGroup ref="exp:instanceAttributes"/>
                  </xs:extension>
                </xs:simpleContent>
              </xs:complexType>
            </xs:element>
            <xs:element name="language-wrapper" nillable="true">
              <xs:complexType>
                <xs:simpleContent>
                  <xs:extension base="xs:language">
                    <xs:attributeGroup ref="exp:instanceAttributes"/>
                  </xs:extension>
                </xs:simpleContent>
              </xs:complexType>
            </xs:element>
            <xs:element name="Name-wrapper" nillable="true">
              <xs:complexType>
                <xs:simpleContent>
                  <xs:extension base="xs:Name">
                    <xs:attributeGroup ref="exp:instanceAttributes"/>
                  </xs:extension>
                </xs:simpleContent>
              </xs:complexType>
            </xs:element>
            <xs:element name="QName-wrapper" nillable="true">
              <xs:complexType>
                <xs:simpleContent>
                  <xs:extension base="xs:QName">
                    <xs:attributeGroup ref="exp:instanceAttributes"/>
                  </xs:extension>
                </xs:simpleContent>
              </xs:complexType>
            </xs:element>
            <xs:element name="NMTOKEN-wrapper" nillable="true">
              <xs:complexType>
                <xs:simpleContent>
                  <xs:extension base="xs:NMTOKEN">
                    <xs:attributeGroup ref="exp:instanceAttributes"/>
                  </xs:extension>
                </xs:simpleContent>
              </xs:complexType>
            </xs:element>
            <xs:element name="anyURI-wrapper" nillable="true">
              <xs:complexType>
                <xs:simpleContent>
                  <xs:extension base="xs:anyURI">
                    <xs:attributeGroup ref="exp:instanceAttributes"/>
                  </xs:extension>
                </xs:simpleContent>
              </xs:complexType>
            </xs:element>
            <xs:element name="hexBinary-wrapper" nillable="true">
              <xs:complexType>
                <xs:simpleContent>
                  <xs:extension base="exp:hexBinary">
                    <xs:attributeGroup ref="exp:instanceAttributes"/>
                  </xs:extension>
                </xs:simpleContent>
              </xs:complexType>
            </xs:element>
            <xs:element name="base64Binary-wrapper" nillable="true">
              <xs:complexType>
                <xs:simpleContent>
                  <xs:extension base="exp:base64Binary">
                    <xs:attributeGroup ref="exp:instanceAttributes"/>
                  </xs:extension>
                </xs:simpleContent>
              </xs:complexType>
            </xs:element>
            <xs:simpleType name="logical">
              <xs:restriction base="xs:string">
                <xs:enumeration value="true"/>
                <xs:enumeration value="false"/>
                <xs:enumeration value="unknown"/>
              </xs:restriction>
            </xs:simpleType>
            <xs:complexType name="complexEntity">
              <xs:sequence>
                <xs:any namespace="##other" processContents="lax"
                        maxOccurs="unbounded"/>
              </xs:sequence>
              <xs:attributeGroup ref="exp:instanceAttributes"/>
            </xs:complexType>
            <xs:element name="complexEntity" type="exp:complexEntity"/>
            <xs:complexType name="uos" abstract="true">
              <xs:attribute name="id" type="xs:ID" use="optional"/>
              <xs:attribute name="express" type="xs:string"
                            use="optional"/>
              <xs:attribute name="edo" type="xs:anyURI" use="optional"/>
            </xs:complexType>
            <xs:element name="uos" type="exp:uos" abstract="true"/>
            <xs:element name="edokey" type="exp:Entity"/>
          </xs:schema>
        XSD
      end

      # @param schema [Model::Declarations::Schema]
      # @param target_namespace [String] the 7.7.2 namespace URI
      # @param prefix [String] the preprocessor-chosen target-namespace
      #   prefix (7.7.1)
      # @param configuration [Configuration] clause 8 directives over
      #   the default binding (naming convention, target namespace,
      #   explicit renames)
      # @return [String] the serialized derived XML schema
      def format(schema, target_namespace: nil,
                 prefix: Uos.default_prefix(schema),
                 base_schema_location: "iso-10303-28-base.xsd",
                 inline_base: false, configuration: Configuration.empty)
        config = configuration || Configuration.empty
        active = active_configuration(config)
        target_namespace ||= config.target_namespace ||
          P28.default_target_namespace(schema.id)
        inline_base ||= active ? config.embed_schema_items? : false
        ctx = Moxml::Context.new
        doc = ctx.create_document
        root = doc.create_element("xs:schema")
        root.set_attributes(
          "targetNamespace" => target_namespace,
          "xmlns:#{prefix}" => target_namespace,
          "xmlns:xs" => XS,
          "xmlns:exp" => COMMON_NS,
          "elementFormDefault" =>
            active ? config.element_form_default : "unqualified",
          "attributeFormDefault" =>
            active ? config.attribute_form_default : "unqualified",
        )
        root.set_attributes("version" => config.schema_version) if
          active && config.schema_version
        doc.add_child(root)
        # inline_base: toolchains that cannot resolve xs:import from
        # an in-memory compilation get the base components inlined
        # (same content, local names); the default emits the
        # normative 7.7.4 import.
        if inline_base
          inline_base_components(doc, prefix)
        else
          root.add_child(import_node(doc, COMMON_NS, base_schema_location))
        end
        schema.types.to_a.each do |type|
          next if active && !config.type_kept?(type.id)

          node = defined_type_node(doc, schema, prefix, type, inline_base,
                                   config)
          root.add_child(node) if node
        end
        schema.entities.to_a.each do |entity|
          next if active && !config.entity_kept?(entity.id)

          root.add_child(entity_type_node(doc, schema, prefix, entity,
                                          inline_base, config))
          root.add_child(entity_element_node(doc, prefix, entity, inline_base,
                                             config))
        end
        uos_node(doc, schema, prefix, inline_base, config).each do |node|
          root.add_child(node)
        end
        doc.to_xml
      end

      def active_configuration(config)
        config&.configured? ? config : nil
      end

      # exp: in the normative import form; the target-namespace
      # prefix when inlined — an unprefixed QName in a schema with a
      # targetNamespace resolves to the empty namespace (XSD QName
      # rules), which stricter engines reject at compile time.
      def exp_name(name, inline, prefix = "exp")
        inline ? "#{prefix}:#{name}" : "exp:#{name}"
      end

      def inline_base_components(doc, prefix)
        root = doc.root
        group = doc.create_element("xs:attributeGroup")
        group.set_attributes("name" => "instanceAttributes")
        id_attr = doc.create_element("xs:attribute")
        id_attr.set_attributes("name" => "id", "type" => "xs:ID",
                               "use" => "optional")
        group.add_child(id_attr)
        root.add_child(group)
        entity = doc.create_element("xs:complexType")
        entity.set_attributes("name" => "Entity", "abstract" => "true")
        { "href" => "xs:anyURI", "ref" => "xs:IDREF",
          "proxy" => "xs:IDREF", "edo" => "xs:anyURI" }.each do |name, type|
          attr = doc.create_element("xs:attribute")
          attr.set_attributes("name" => name, "type" => type,
                              "use" => "optional")
          entity.add_child(attr)
        end
        group_ref = doc.create_element("xs:attributeGroup")
        group_ref.set_attributes("ref" => exp_name("instanceAttributes", true,
                                                   prefix))
        entity.add_child(group_ref)
        root.add_child(entity)
        entity_el = doc.create_element("xs:element")
        entity_el.set_attributes(
          "name" => "Entity", "type" => exp_name("Entity", true, prefix),
          "abstract" => "true"
        )
        root.add_child(entity_el)
        hex = doc.create_element("xs:complexType")
        hex.set_attributes("name" => "hexBinary")
        content = doc.create_element("xs:simpleContent")
        extension = doc.create_element("xs:extension")
        extension.set_attributes("base" => "xs:hexBinary")
        extra = doc.create_element("xs:attribute")
        extra.set_attributes("name" => "extraBits", "type" => "xs:integer",
                             "use" => "optional")
        extension.add_child(extra)
        content.add_child(extension)
        hex.add_child(content)
        root.add_child(hex)
        inline_base64_binary(doc, prefix, root)
        inline_wrapper_components(doc, prefix, root)
        logical = doc.create_element("xs:simpleType")
        logical.set_attributes("name" => "logical")
        restriction = doc.create_element("xs:restriction")
        restriction.set_attributes("base" => "xs:string")
        %w[true false unknown].each do |value|
          facet = doc.create_element("xs:enumeration")
          facet.set_attributes("value" => value)
          restriction.add_child(facet)
        end
        logical.add_child(restriction)
        root.add_child(logical)
        complex = doc.create_element("xs:complexType")
        complex.set_attributes("name" => "complexEntity")
        seq = doc.create_element("xs:sequence")
        any = doc.create_element("xs:any")
        any.set_attributes("namespace" => "##targetNamespace",
                           "processContents" => "lax",
                           "maxOccurs" => "unbounded")
        seq.add_child(any)
        complex.add_child(seq)
        group_ref2 = doc.create_element("xs:attributeGroup")
        group_ref2.set_attributes("ref" => exp_name("instanceAttributes", true,
                                                    prefix))
        complex.add_child(group_ref2)
        root.add_child(complex)
        complex_el = doc.create_element("xs:element")
        complex_el.set_attributes(
          "name" => "complexEntity",
          "type" => exp_name("complexEntity", true, prefix),
        )
        root.add_child(complex_el)
        # distinct name: the derived schema declares its own uos type
        # extending this carrier, so a second global "uos" here would
        # be a duplicate declaration
        uos_type = doc.create_element("xs:complexType")
        uos_type.set_attributes("name" => "uos_base", "abstract" => "true")
        %w[id express edo].zip(%w[xs:ID xs:string xs:anyURI])
          .each do |(name, type)|
          attr = doc.create_element("xs:attribute")
          attr.set_attributes("name" => name, "type" => type,
                              "use" => "optional")
          uos_type.add_child(attr)
        end
        root.add_child(uos_type)
        uos_el = doc.create_element("xs:element")
        uos_el.set_attributes("name" => "uos_base", "type" => "uos_base",
                              "abstract" => "true")
        root.add_child(uos_el)
        edokey = doc.create_element("xs:element")
        edokey.set_attributes("name" => "edokey",
                              "type" => exp_name("Entity", true, prefix))
        root.add_child(edokey)
      end

      def import_node(doc, namespace, location)
        node = doc.create_element("xs:import")
        node.set_attributes("namespace" => namespace,
                            "schemaLocation" => location)
        node
      end

      # exp:base64Binary (8.2.1.1), mirroring exp:hexBinary.
      def inline_base64_binary(doc, _prefix, root)
        type = doc.create_element("xs:complexType")
        type.set_attributes("name" => "base64Binary")
        content = doc.create_element("xs:simpleContent")
        extension = doc.create_element("xs:extension")
        extension.set_attributes("base" => "xs:base64Binary")
        extra = doc.create_element("xs:attribute")
        extra.set_attributes("name" => "extraBits", "type" => "xs:integer",
                             "use" => "optional")
        extension.add_child(extra)
        content.add_child(extension)
        type.add_child(content)
        root.add_child(type)
      end

      # The clause 7.4.1 Base XML Schema instance elements the
      # configured aggregate and type-tag encodings reference.
      INLINE_WRAPPERS = {
        "boolean-wrapper" => "xs:boolean",
        "logical-wrapper" => "logical",
        "long-wrapper" => "xs:integer",
        "integer-wrapper" => "xs:integer",
        "double-wrapper" => "xs:double",
        "decimal-wrapper" => "xs:decimal",
        "string-wrapper" => "xs:string",
        "generalString-wrapper" => "xs:string",
        "language-wrapper" => "xs:language",
        "Name-wrapper" => "xs:Name",
        "QName-wrapper" => "xs:QName",
        "NMTOKEN-wrapper" => "xs:NMTOKEN",
        "anyURI-wrapper" => "xs:anyURI",
        "hexBinary-wrapper" => "hexBinary",
        "base64Binary-wrapper" => "base64Binary",
      }.freeze

      def inline_wrapper_components(doc, prefix, root)
        INLINE_WRAPPERS.each do |name, base|
          root.add_child(wrapper_element(doc, prefix, name, base))
        end
      end

      def wrapper_element(doc, prefix, name, base)
        element = doc.create_element("xs:element")
        element.set_attributes("name" => name, "nillable" => "true")
        complex_type = doc.create_element("xs:complexType")
        simple_content = doc.create_element("xs:simpleContent")
        extension = doc.create_element("xs:extension")
        extension.set_attributes(
          "base" => base_prefix_for(base, prefix),
        )
        group_ref = doc.create_element("xs:attributeGroup")
        group_ref.set_attributes("ref" => "#{prefix}:instanceAttributes")
        extension.add_child(group_ref)
        simple_content.add_child(extension)
        complex_type.add_child(simple_content)
        element.add_child(complex_type)
        element
      end

      def base_prefix_for(base, prefix)
        return "#{prefix}:#{base}" unless base.include?(":")

        base
      end

      # 7.1.2 identifier mapping, configured per clause 8: the
      # naming-convention (initial-upper default) then the explicit
      # rename (10.2.1), looked up by kind ("types", "entities") and
      # pair ("Entity.attr" for attributes). A configuration that is
      # not active keeps the clause 7 default conversion byte-for-byte.
      def mapped(express_id, config = nil, kind = nil, scope: nil,
                 entity_ids: [], attribute_id: nil, declaring_entity: nil)
        active = active_configuration(config)
        return express_id.to_s.sub(/\A./, &:upcase) if active.nil?

        case kind
        when :attribute
          ids = Array(entity_ids).map(&:to_s)
          if scope&.include?(".")
            entity_id, attr_id = scope.split(".", 2)
            ids.unshift(entity_id)
            attribute_id ||= attr_id
          end
          active.name_for(
            express_id, kind: :attribute, entity_ids: ids.uniq,
                        attribute_id: attribute_id || express_id,
                        declaring_entity: declaring_entity
          )
        else
          active.name_for(express_id, kind: kind || :entity)
        end
      end

      # 7.3/8.3: defined types over simple/enum/aggregates.
      def defined_type_node(doc, schema, prefix, type, inline, config = nil)
        underlying = type.underlying_type
        active = active_configuration(config)
        if active
          return configured_defined_type_node(doc, schema, prefix, type, inline,
                                              active)
        end

        case kind_of(schema, underlying)
        when :enumeration
          simple_type_node(doc, prefix, mapped(type.id, config, :type),
                           "xs:string") do |restriction|
            underlying.items.to_a.each do |item|
              facet = doc.create_element("xs:enumeration")
              facet.set_attributes("value" => item.id.to_s)
              restriction.add_child(facet)
            end
          end
        when :simple
          simple_type_node(doc, prefix, mapped(type.id, config, :type),
                           simple_type_name(schema, underlying, inline))
        when :aggregate
          list_type_node(doc, schema, prefix, type.id, underlying, inline,
                         config)
        end
      end

      # Clause 8.3 configured definitions: map (8.3.6), notation
      # (8.3.1.3), tagless aggregate forms (8.2.2/8.3.2).
      def configured_defined_type_node(doc, schema, prefix, type, inline,
                                       config)
        name = mapped(type.id, config, :type)
        underlying_info = TypeInfo.resolve(schema, type.underlying_type,
                                           type_ids: [type.id])
        info = underlying_info.dup
        info.defined_type = type
        map = config_map_for_definition(config, info)
        if map
          config.validate_map!(map, info.map_fundamental)
          return simple_type_node(doc, prefix, name, map)
        end

        notation = config.notation_for(type_ids: info.type_ids)
        if notation && info.simple? && info.kind == :string
          base = configured_simple_type_name(schema, underlying_info, inline,
                                             config)
          return notation_type_node(doc, name, base, notation)
        end

        case info.kind
        when :enumeration
          simple_type_node(doc, prefix, name, "xs:string") do |restriction|
            info.enumeration.items.to_a.each do |item|
              facet = doc.create_element("xs:enumeration")
              facet.set_attributes("value" => item.id.to_s)
              restriction.add_child(facet)
            end
          end
        when :aggregate
          configured_aggregate_type_node(doc, schema, prefix, name, info,
                                         inline, config)
        when :select
          raise Expressir::Error,
                "SELECT type '#{type.id}' is outside the v1 " \
                "configured derivation (TODO.p28/05 boundary)"
        else
          base = configured_simple_type_name(schema, underlying_info, inline,
                                             config)
          simple_type_node(doc, prefix, name, base)
        end
      end

      def config_map_for_definition(config, info)
        return nil unless info.simple? && info.map_fundamental

        config.map_for(type_ids: info.type_ids)
      end

      # 8.3.2 + 8.2.2: tree forms of aggregate defined types.
      def configured_aggregate_type_node(doc, schema, prefix, name, info,
                                         inline, config)
        base = info.base
        tagless = config.tagless_for(
          type_ids: info.type_ids,
          default: default_tagless?(info, config),
        )
        if tagless
          return entity_refs_type_node(doc, name) if base.entity?

          item_type = configured_simple_type_name(schema, base, inline, config)
          return simple_list_node(doc, name, item_type)
        end

        sequence_of_elements_type_node(doc, schema, prefix, name, base,
                                       inline, config)
      end

      def default_tagless?(info, config)
        base = info.base
        return false unless base
        return false if base.entity?
        return true if base.enumeration?

        if base.simple?
          if %i[string binary].include?(base.kind)
            base_map = config.map_for(type_ids: base.type_ids)
            return !base_map.nil? && config.whitespace_free_map?(base_map)
          end
          return true
        end
        false
      end

      def configured_aggregate_tagless(_schema, config, info, entity_ids: [],
                                       attribute_id: nil,
                                       declaring_entity: nil)
        config.tagless_for(
          type_ids: info.type_ids, entity_ids: entity_ids,
          attribute_id: attribute_id,
          declaring_entity: declaring_entity,
          default: default_tagless?(info, config)
        )
      end

      # 8.2.2.3: simple list type over the configured item type.
      def simple_list_node(doc, name, item_type)
        node = doc.create_element("xs:simpleType")
        node.set_attributes("name" => name) if name
        list = doc.create_element("xs:list")
        list.set_attributes("itemType" => item_type)
        node.add_child(list)
        node
      end

      # 8.2.2.8.1: xs:IDREFS restriction for entity aggregates with
      # tagless="true".
      def entity_refs_type_node(doc, name)
        node = doc.create_element("xs:simpleType")
        node.set_attributes("name" => name) if name
        restriction = doc.create_element("xs:restriction")
        restriction.set_attributes("base" => "xs:IDREFS")
        node.add_child(restriction)
        node
      end

      # 7.2.2.2 + 8.2.2.2: sequence-of-elements complexType.
      def sequence_of_elements_type_node(doc, schema, prefix, name, base,
                                         inline, config)
        node = doc.create_element("xs:complexType")
        node.set_attributes("name" => name) if name
        sequence = doc.create_element("xs:sequence")
        component = doc.create_element("xs:element")
        component.set_attributes(
          "ref" => instance_element_ref(schema, base, prefix, inline, config),
          "minOccurs" => "0", "maxOccurs" => "unbounded"
        )
        sequence.add_child(component)
        node.add_child(sequence)
        node
      end

      def instance_element_ref(_schema, info, prefix, inline, config)
        if info.entity?
          "#{prefix}:#{mapped(info.entity.id, config, :entity)}"
        elsif info.defined_type
          name = TypeInfo.instance_element_name(info, config)
          "#{prefix}:#{name}"
        else
          map = info.simple? ? config.map_for(type_ids: info.type_ids) : nil
          name = TypeInfo.instance_element_name(info, config, map: map)
          exp_name(name, inline, prefix)
        end
      end

      # 8.3.1.3 / 8.6.4.1: the xml:notation extension form.
      def notation_type_node(doc, name, base, notation)
        node = doc.create_element("xs:complexType")
        node.set_attributes("name" => name) if name
        content = doc.create_element("xs:simpleContent")
        extension = doc.create_element("xs:extension")
        extension.set_attributes("base" => base)
        attribute = doc.create_element("xs:attribute")
        attribute.set_attributes("ref" => "xml:notation", "fixed" => notation)
        extension.add_child(attribute)
        content.add_child(extension)
        node.add_child(content)
        node
      end

      def simple_type_node(doc, _prefix, express_id, base)
        node = doc.create_element("xs:simpleType")
        node.set_attributes("name" => express_id.to_s)
        restriction = doc.create_element("xs:restriction")
        restriction.set_attributes("base" => base)
        node.add_child(restriction)
        if block_given?
          yield restriction
        end
        node
      end

      # 7.3.2/8.2.2.3: aggregates of simple base types derive from
      # xs:list over the base's item type.
      def list_type_node(doc, schema, _prefix, express_id, aggregate, inline,
                         config = nil)
        node = doc.create_element("xs:simpleType")
        node.set_attributes("name" => mapped(express_id, config, :type))
        list = doc.create_element("xs:list")
        base = aggregate.base_type
        list.set_attributes(
          "itemType" => simple_type_name(schema, base, inline, config),
        )
        node.add_child(list)
        node
      end

      # 7.6.4: extension of exp:Entity, xs:all over the closure
      # union, abstract per ABSTRACT SUPERTYPE. The configured
      # derivation applies clause 8.6/9.4 accessor representations.
      def entity_type_node(doc, schema, prefix, entity, inline, config = nil)
        active = active_configuration(config)
        if active
          return configured_entity_type_node(doc, schema, prefix, entity,
                                             inline, active)
        end

        node = doc.create_element("xs:complexType")
        node.set_attributes("name" => mapped(entity.id, config, :entity))
        node.set_attributes("abstract" => "true") if entity.abstract
        content = doc.create_element("xs:complexContent")
        extension = doc.create_element("xs:extension")
        extension.set_attributes("base" => exp_name("Entity", inline, prefix))
        all_node = doc.create_element("xs:all")
        closure_attributes(entity).each do |attribute|
          scope = "#{entity.id}.#{attribute.id}"
          accessor = accessor_node(doc, schema, prefix, attribute, inline,
                                   config, scope)
          all_node.add_child(accessor) if accessor
        end
        extension.add_child(all_node)
        content.add_child(extension)
        node.add_child(content)
        node
      end

      def configured_entity_type_node(doc, schema, prefix, entity, inline,
                                      config)
        node = doc.create_element("xs:complexType")
        node.set_attributes("name" => mapped(entity.id, config, :entity))
        node.set_attributes("abstract" => "true") if entity.abstract
        entity_ids = [entity.id] +
          Array(entity.supertype_closure).map(&:id)
        specs = closure_attributes(entity).filter_map do |attribute|
          next unless config.attribute_kept?(
            attribute_id: attribute.id, entity_ids: entity_ids,
          )

          configured_accessor_spec(doc, schema, prefix, attribute,
                                   entity_ids, inline, config)
        end
        apply_facet(node, config.facet_for(entity.id))
        simple = specs.find { |spec| spec[:mode] == :simple_content }
        if simple
          configured_simple_content_body(doc, node, specs, simple)
        else
          configured_complex_content_body(doc, prefix, node, specs, inline)
        end
        node
      end

      def configured_complex_content_body(doc, prefix, node, specs, inline)
        content = doc.create_element("xs:complexContent")
        extension = doc.create_element("xs:extension")
        extension.set_attributes("base" => exp_name("Entity", inline, prefix))
        elements = specs.select do |spec|
          ELEMENT_SPEC_MODES.include?(spec[:mode])
        end
        attributes = specs.select { |spec| spec[:mode] == :attribute }
        if !elements.empty? || specs.empty?
          all_node = doc.create_element("xs:all")
          elements.each { |spec| all_node.add_child(spec[:node]) }
          extension.add_child(all_node)
        end
        attributes.each { |spec| extension.add_child(spec[:node]) }
        content.add_child(extension)
        node.add_child(content)
      end

      def configured_simple_content_body(doc, node, specs, simple)
        others = specs.reject { |spec| spec[:mode] == :simple_content }
        others.each do |spec|
          next if spec[:mode] == :attribute

          raise Expressir::UsageError,
                "no-tag-simple requires every other mapped attribute " \
                "of the entity to use exp-attribute=\"attribute-content\""
        end
        content = doc.create_element("xs:simpleContent")
        extension = doc.create_element("xs:extension")
        extension.set_attributes("base" => simple[:base_type])
        others.each { |spec| extension.add_child(spec[:node]) }
        content.add_child(extension)
        node.add_child(content)
      end

      def apply_facet(node, facet)
        return if facet.nil? || facet.to_s.empty?

        facet.to_s.split(/\s+/).each do |pair|
          name, value = pair.split("=", 2)
          next unless name && value

          node.set_attributes(name => value)
        end
      end

      ELEMENT_SPEC_MODES = %i[element ref].freeze

      AccessorContext = Struct.new(
        :doc, :schema, :prefix, :inline, :config, :info, :name, :map_type,
        :optional, :use, :entity_ids, :attribute_id, keyword_init: true
      )

      def configured_accessor_spec(doc, schema, prefix, attribute, entity_ids,
                                   inline, config)
        info = TypeInfo.resolve(schema, attribute.type)
        type_kind = info.entity? ? :entity : :other
        exp_attribute = config.exp_attribute_for(
          type_kind: type_kind, entity_ids: entity_ids,
          attribute_id: attribute.id
        )
        content = config.content_for(entity_ids: entity_ids,
                                     attribute_id: attribute.id)
        use_id = config.use_id_for(entity_ids: entity_ids,
                                   attribute_id: attribute.id)
        exp_type = if info.entity?
                     config.exp_type_for_entity([info.entity.id])
                   else
                     config.exp_type_for_type(info.type_ids)
                   end
        content = effective_content(content, use_id, exp_type)
        notation = config.notation_for(
          type_ids: info.type_ids, entity_ids: entity_ids,
          attribute_id: attribute.id
        )
        context = AccessorContext.new(
          doc: doc, schema: schema, prefix: prefix, inline: inline,
          config: config, info: info,
          name: mapped(attribute.id, config, :attribute, entity_ids: entity_ids,
                                                         attribute_id: attribute.id),
          map_type: configured_attribute_map(config, info, entity_ids,
                                             attribute.id),
          optional: attribute.respond_to?(:optional) && attribute.optional,
          use: config.use_for(entity_ids: entity_ids,
                              attribute_id: attribute.id),
          entity_ids: entity_ids, attribute_id: attribute.id
        )
        representation = applied_representation(exp_attribute, info)

        case representation
        when "attribute-content"
          configured_attribute_content_spec(context)
        when "double-tag"
          configured_double_tag_spec(context)
        when "type-tag"
          configured_type_tag_spec(context)
        when "no-tag-simple"
          {
            mode: :simple_content,
            info: info,
            base_type: configured_simple_type_name(
              schema, info, inline, config, attr_map: context.map_type
            ),
            attribute: attribute,
          }
        else
          configured_attribute_tag_spec(context, notation: notation,
                                                 content: content)
        end
      end

      # Directives outside the v1 configured surface (no-tag, type-tag
      # on non-entity data types, double-tag on aggregates) keep the
      # default representation (D-04).
      def applied_representation(exp_attribute, info)
        case exp_attribute
        when "no-tag"
          info.entity? ? "double-tag" : "attribute-tag"
        when "type-tag"
          info.entity? ? "type-tag" : "attribute-tag"
        when "no-tag-simple"
          info.simple? ? "no-tag-simple" : "attribute-tag"
        when "double-tag"
          info.entity? || info.simple? ? "double-tag" : "attribute-tag"
        else
          exp_attribute
        end
      end

      def effective_content(content, use_id, exp_type)
        return "value" if use_id
        return "value" if content == "value"
        return "ref" if content == "ref"
        return "value" if exp_type == "value"

        "ref"
      end

      def configured_attribute_map(config, info, entity_ids, attribute_id)
        return nil unless info.simple? && info.map_fundamental

        explicit = config.explicit_attribute_map(
          attribute_id: attribute_id, entity_ids: entity_ids,
        )
        return explicit if explicit
        return nil if info.defined_type

        config.map_for(type_ids: info.type_ids)
      end

      def configured_attribute_content_spec(context)
        node = context.doc.create_element("xs:attribute")
        node.set_attributes("name" => context.name)
        node.set_attributes(
          "use" => accessor_use(context.use, context.optional),
        )
        if context.info.entity?
          node.set_attributes("type" => "xs:IDREF")
        elsif context.info.aggregate?
          configured_attribute_content_aggregate(context, node)
        else
          node.set_attributes(
            "type" => configured_simple_type_name(
              context.schema, context.info, context.inline, context.config,
              attr_map: context.map_type
            ),
          )
        end
        { mode: :attribute, node: node }
      end

      def configured_attribute_content_aggregate(context, node)
        info = context.info
        tagless = configured_aggregate_tagless(
          context.schema, context.config, info,
          entity_ids: context.entity_ids, attribute_id: context.attribute_id
        )
        if tagless && info.base.entity?
          node.add_child(entity_refs_type_node(context.doc, nil))
        elsif tagless
          item = configured_simple_type_name(
            context.schema, info.base, context.inline, context.config
          )
          node.add_child(simple_list_node(context.doc, nil, item))
        else
          node.set_attributes("type" => "xs:IDREF")
        end
      end

      def configured_double_tag_spec(context)
        node = context.doc.create_element("xs:element")
        node.set_attributes("name" => context.name)
        apply_element_occurrence!(node, context.optional, context.use)
        content = context.doc.create_element("xs:complexType")
        sequence = context.doc.create_element("xs:sequence")
        inner = context.doc.create_element("xs:element")
        inner.set_attributes(
          "ref" => double_tag_inner_ref(context), "minOccurs" => "0",
        )
        sequence.add_child(inner)
        content.add_child(sequence)
        node.add_child(content)
        { mode: :element, node: node }
      end

      def double_tag_inner_ref(context)
        if context.info.entity?
          entity_name = mapped(context.info.entity.id, context.config, :entity)
          "#{context.prefix}:#{entity_name}"
        else
          instance_element_ref(
            context.schema, context.info, context.prefix, context.inline,
            context.config
          )
        end
      end

      def configured_type_tag_spec(context)
        node = context.doc.create_element("xs:element")
        entity_name = mapped(context.info.entity.id, context.config, :entity)
        node.set_attributes("ref" => "#{context.prefix}:#{entity_name}")
        apply_element_occurrence!(node, context.optional, context.use)
        { mode: :ref, node: node }
      end

      def configured_attribute_tag_spec(context, notation:, content:)
        node = context.doc.create_element("xs:element")
        node.set_attributes("name" => context.name)
        apply_element_occurrence!(node, context.optional, context.use)
        if context.info.entity?
          configured_entity_attribute_tag_content(context, node, content)
        elsif context.info.aggregate?
          configured_aggregate_accessor_content(context, node)
        elsif context.info.simple? || context.info.enumeration?
          configured_simple_attribute_tag_content(context, node, notation)
        else
          raise Expressir::Error,
                "attribute '#{context.name}' type is outside the v1 " \
                "configured derivation (TODO.p28/05 boundary)"
        end
        { mode: :element, node: node }
      end

      def configured_entity_attribute_tag_content(context, node, content)
        if content == "value"
          entity_name = mapped(context.info.entity.id, context.config, :entity)
          node.set_attributes("type" => "#{context.prefix}:#{entity_name}")
        else
          node.add_child(ref_form_node(context.doc, context.inline,
                                       context.prefix))
        end
      end

      def configured_simple_attribute_tag_content(context, node, notation)
        info = context.info
        type_name = configured_simple_type_name(
          context.schema, info, context.inline, context.config,
          attr_map: context.map_type
        )
        if notation && info.simple? && info.kind == :string &&
            info.defined_type.nil?
          node.add_child(notation_type_node(context.doc, nil, type_name,
                                            notation))
        else
          node.set_attributes("type" => type_name)
        end
      end

      def configured_aggregate_accessor_content(context, node)
        info = context.info
        base = info.base
        unless base
          raise Expressir::Error,
                "unresolved aggregate base type in configured derivation"
        end
        tagless = configured_aggregate_tagless(
          context.schema, context.config, info,
          entity_ids: context.entity_ids, attribute_id: context.attribute_id
        )
        if base.entity?
          if tagless
            node.add_child(entity_refs_type_node(context.doc, nil))
          else
            node.add_child(
              configured_entity_aggregate_content(
                context.doc, context.prefix, base, context.config
              ),
            )
          end
        elsif tagless
          item = configured_simple_type_name(
            context.schema, base, context.inline, context.config
          )
          node.add_child(simple_list_node(context.doc, nil, item))
        else
          node.add_child(
            sequence_of_elements_type_node(
              context.doc, context.schema, context.prefix, nil, base,
              context.inline, context.config
            ),
          )
        end
      end

      def configured_entity_aggregate_content(doc, prefix, base, config)
        content = doc.create_element("xs:complexType")
        sequence = doc.create_element("xs:sequence")
        component = doc.create_element("xs:element")
        component.set_attributes(
          "ref" => "#{prefix}:#{mapped(base.entity.id, config, :entity)}",
          "minOccurs" => "0", "maxOccurs" => "unbounded"
        )
        sequence.add_child(component)
        content.add_child(sequence)
        content
      end

      def apply_element_occurrence!(node, optional, use)
        case use
        when "required"
          nil
        when "optional"
          node.set_attributes("minOccurs" => "0", "nillable" => "true")
        else
          node.set_attributes("minOccurs" => "0", "nillable" => "true") if
            optional
        end
      end

      def accessor_use(use, optional)
        return use if %w[optional required].include?(use)

        optional ? "optional" : "required"
      end

      def configured_simple_type_name(_schema, info, inline, config,
                                      attr_map: nil)
        if info.defined_type
          if attr_map
            config.validate_map!(attr_map, info.map_fundamental)
            return attr_map
          end
          return mapped(info.defined_type.id, config, :type)
        end

        map = attr_map ||
          (info.simple? ? config.map_for(type_ids: info.type_ids) : nil)
        config.validate_map!(map, info.map_fundamental) if
          map && info.map_fundamental

        case info.kind
        when :boolean then "xs:boolean"
        when :logical then exp_name("logical", inline)
        when :binary
          if map == "xs:base64Binary"
            exp_name("base64Binary", inline)
          else
            exp_name("hexBinary", inline)
          end
        when :integer then map || "xs:integer"
        when :real, :number then map || "xs:double"
        when :string, :aggregate then map || "xs:string"
        when :enumeration
          raise Expressir::Error,
                "anonymous enumeration type needs a defined TYPE wrapper"
        else
          raise Expressir::Error,
                "type outside the v1 configured derivation"
        end
      end

      # 7.6.5: the global instance element, in the exp:Entity
      # substitution group.
      def entity_element_node(doc, prefix, entity, inline, config = nil)
        active = active_configuration(config)
        name = mapped(entity.id, config, :entity)
        node = doc.create_element("xs:element")
        node.set_attributes(
          "name" => name,
          "type" => "#{prefix}:#{name}",
          "substitutionGroup" => exp_name("Entity", inline, prefix),
        )
        node.set_attributes("nillable" => "true") if active
        node
      end

      # 7.6.3: one accessor element per mapped attribute; OPTIONAL
      # attributes are minOccurs="0"; aggregates carry their
      # occurrence bounds.
      #
      # Entity-typed accessors carry the REF form (exp:Entity —
      # content-free, the ref/href IDREF attributes): a P21
      # entity-valued position holds a reference (#N), never inline
      # content, and the full validated form stays on the GLOBAL
      # entity element (substitutionGroup exp:Entity). Typing the
      # accessor with the entity's own complexType demanded that
      # content inside by-reference occurrences — `<Widget ref="id2"/>`
      # could not validate (#565, exposed by leptris 1.9.383 fixing
      # the empty-instance bypass #1860).
      def accessor_node(doc, schema, prefix, attribute, inline, config = nil,
                        scope = nil)
        type = attribute.type
        optional = attribute.respond_to?(:optional) && attribute.optional
        kind = kind_of(schema, type)
        node = doc.create_element("xs:element")
        node.set_attributes("name" => mapped(attribute.id, config, :attribute,
                                             scope: scope))
        node.set_attributes("minOccurs" => "0") if optional
        case kind
        when :entity
          # exp:Entity is abstract — an element cannot use it as its
          # type directly (libxml2 rejects the schema); the concrete
          # ref form is an anonymous empty extension carrying the
          # base's ref/href attributes.
          node.add_child(ref_form_node(doc, inline, prefix))
        when :entity_aggregate
          node.add_child(aggregate_content_node(doc, schema, prefix, type,
                                                config, inline: inline))
        when :aggregate
          node.add_child(inline_list_node(doc, schema, type, inline))
        when :select
          raise Expressir::Error,
                "SELECT accessor '#{attribute.id}' is outside the v1 " \
                "default derivation (TODO.p28/03 boundary)"
        else
          node.set_attributes("type" => simple_type_name(schema, type, inline,
                                                         config))
        end
        node
      end

      # An aggregate declared directly on the attribute (no defined
      # TYPE): an inline xs:list over the base item type.
      def inline_list_node(doc, schema, aggregate, inline)
        base = aggregate.base_type
        node = doc.create_element("xs:simpleType")
        list = doc.create_element("xs:list")
        list.set_attributes("itemType" => simple_type_name(schema, base, inline))
        node.add_child(list)
        node
      end

      # Aggregates of entity base: the accessor wraps unqualified
      # component elements typed by the component entity (9.2.6.1
      # worked example shape).
      def aggregate_content_node(doc, schema, prefix, aggregate, config = nil,
                                 inline: false)
        base = aggregate.base_type
        target = entity_id_of(schema, base)
        name = mapped(target, config, :entity)
        content = doc.create_element("xs:complexType")
        sequence = doc.create_element("xs:sequence")
        component = doc.create_element("xs:element")
        # Aggregate members hold REFERENCES to entity instances
        # (P21 #N ids), so the component element carries the
        # content-free ref form (exp:Entity) — the full validated
        # form stays on the global entity element (#565).
        component.set_attributes(
          "name" => name,
          "minOccurs" => "0",
          "maxOccurs" => "unbounded",
        )
        component.add_child(ref_form_node(doc, inline, prefix))
        sequence.add_child(component)
        content.add_child(sequence)
        content
      end

      # The concrete ref form: an anonymous empty extension of
      # exp:Entity — content-free, carrying the base's ref/href
      # attributes. Entity-valued positions in a P21 instance hold
      # references (#N ids), never inline content (#565).
      def ref_form_node(doc, inline, prefix)
        content = doc.create_element("xs:complexContent")
        extension = doc.create_element("xs:extension")
        extension.set_attributes("base" => exp_name("Entity", inline, prefix))
        content.add_child(extension)
        content
      end

      # 7.8/8.8: the context-schema specific uos element — in the
      # exp:uos substitution group, extending the exp:uos carrier,
      # with a repeating choice over the exp:Entity substitution
      # head (every entity instance element) and the complexEntity
      # carrier. 10.3.8: the configured name renames it.
      def uos_node(doc, _schema, prefix, inline, config = nil)
        active = active_configuration(config)
        uos_name = active ? active.uos_element_name : "uos"
        # inline mode names the carrier uos_base (the derived type
        # is uos); the imported base schema names it exp:uos
        carrier = inline ? "#{prefix}:uos_base" : "exp:uos"
        element = doc.create_element("xs:element")
        element.set_attributes(
          "name" => uos_name,
          "type" => "#{prefix}:#{uos_name}",
          "substitutionGroup" => carrier,
        )
        node = doc.create_element("xs:complexType")
        node.set_attributes("name" => uos_name)
        complex_content = doc.create_element("xs:complexContent")
        extension = doc.create_element("xs:extension")
        extension.set_attributes("base" => carrier)
        choice = doc.create_element("xs:choice")
        choice.set_attributes("minOccurs" => "0", "maxOccurs" => "unbounded")
        head = doc.create_element("xs:element")
        head.set_attributes("ref" => exp_name("Entity", inline, prefix))
        choice.add_child(head)
        complex = doc.create_element("xs:element")
        complex.set_attributes("ref" => exp_name("complexEntity", inline, prefix))
        choice.add_child(complex)
        extension.add_child(choice)
        complex_content.add_child(extension)
        node.add_child(complex_content)
        [element, node]
      end

      def closure_attributes(entity)
        (entity.supertype_closure.to_a + [entity])
          .flat_map { |decl| Array(decl.attributes) }
          .select { |attr| attr.instance_of?(Model::Declarations::Attribute) }
          .reject do |attr|
            attr.respond_to?(:kind) &&
              [Model::Declarations::Attribute::DERIVED,
               Model::Declarations::Attribute::INVERSE].include?(attr.kind)
          end
          .uniq { |attr| attr.id&.safe_downcase }
      end

      # 7.2/7.3 kind resolution over the type face.
      def kind_of(schema, type)
        case type
        when Model::DataTypes::Enumeration
          :enumeration
        when Model::DataTypes::Boolean, Model::DataTypes::Logical,
             Model::DataTypes::Binary, Model::DataTypes::Integer,
             Model::DataTypes::Real, Model::DataTypes::Number,
             Model::DataTypes::String
          :simple
        when Model::DataTypes::Select
          :select
        else
          if type.respond_to?(:base_type) && type.base_type
            base = type.base_type
            if entity_type?(schema, base)
              :entity_aggregate
            else
              :aggregate
            end
          elsif entity_type?(schema, type)
            :entity
          else
            defined_kind(schema, type)
          end
        end
      end

      def defined_kind(schema, type)
        return :string unless type.is_a?(Model::References::SimpleReference)

        id = type.respond_to?(:base_path) && type.base_path ? type.base_path.to_s.split(".").last : type.id
        decl = id &&
          Array(schema.types).find do |candidate|
            candidate.id&.safe_downcase == id
          end
        return :string unless decl

        kind_of(schema, decl.underlying_type)
      end

      def entity_type?(schema, type)
        return false unless type.is_a?(Model::References::SimpleReference)

        id = type.respond_to?(:base_path) && type.base_path ? type.base_path.to_s.split(".").last : type.id
        id && Array(schema.entities)
          .any? { |entity| entity.id&.safe_downcase == id }
      end

      def entity_id_of(schema, type)
        id = type.respond_to?(:base_path) && type.base_path ? type.base_path.to_s.split(".").last : type.id
        decl = Array(schema.entities).find do |entity|
          entity.id&.safe_downcase == id
        end
        raise Expressir::Error, "no entity '#{id}' in '#{schema.id}'" unless decl

        decl.id
      end

      def type_id(type)
        type.respond_to?(:base_path) && type.base_path ? type.base_path.to_s.split(".").last : type.id
      end

      # 7.2.1: the XML Schema data type for a simple/defined face.
      def simple_type_name(_schema, type, inline, config = nil)
        case type
        when Model::DataTypes::Boolean then "xs:boolean"
        when Model::DataTypes::Logical then exp_name("logical", inline)
        when Model::DataTypes::Binary then exp_name("hexBinary", inline)
        when Model::DataTypes::Integer then "xs:integer"
        when Model::DataTypes::Real, Model::DataTypes::Number then "xs:double"
        when Model::DataTypes::String then "xs:string"
        when Model::DataTypes::Enumeration
          raise Expressir::Error,
                "anonymous enumeration type needs a defined TYPE wrapper"
        else
          if type.respond_to?(:base_type) && type.base_type
            return "xs:string" # xs:list-derived aggregate
          end

          mapped(type_id(type), config, :type).to_s
        end
      end
    end
  end
end
