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
    # Configured derivation (clause 8/10, TODO.p28/05) applies the
    # clause 8.6 accessor representations, tag-source dynamic subtype
    # elements, no-tag accessor expansion, type-tag on named non-entity
    # data types, nested aggregate forms, synthetic/new entity types,
    # inverse, implementation/ref, single-supertype inheritance
    # mapping (including 8.5.4.3/8.5.4.4 attribute redeclarations in
    # conformance class 2 and the class-1 redeclaration exception),
    # generate-keys identity constraints and the schema/document
    # directives. The D-04 residuals are closed: map="xs:year" emits the
    # xs-year extension simpleType (P28::Year); external schema content
    # (implementation 10.2.21, ref 10.2.19, containerObject
    # implementation 10.3.7.3) is declared via external_schema_locations
    # and validated through P28::Validation.
    #
    # v1 boundary, stated: constrained widths/precisions do not emit
    # facet restrictions; SELECT accessors map their declared members
    # as a choice (the full 7.4 select machinery, including
    # extensible-select fallbacks, is future work); cross-schema
    # supertypes raise rather than silently dropping attributes.
    module Xsd
      XS = "http://www.w3.org/2001/XMLSchema"
      CONTENT_DERIVATIONS = %w[complexContent simpleContent].freeze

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
      # @param external_schema_locations [Hash<String, String>]
      #   namespace URI => schemaLocation for user-supplied external
      #   XML Schema documents referenced by ref (10.2.19),
      #   implementation (10.2.21) or containerObject implementation
      #   (10.3.7.3); each emits an xs:import declaration
      # @return [String] the serialized derived XML schema
      def format(schema, target_namespace: nil,
                 prefix: Uos.default_prefix(schema),
                 base_schema_location: "iso-10303-28-base.xsd",
                 inline_base: false, configuration: Configuration.empty,
                 external_schema_locations: nil)
        config = configuration || Configuration.empty
        active = active_configuration(config)
        target_namespace ||= config.target_namespace ||
          P28.default_target_namespace(schema.id)
        inline_base ||= active ? config.embed_schema_items? : false
        aliases = namespace_aliases(active)
        xs_prefix = aliases.fetch(XS, "xs")
        exp_prefix = aliases.fetch(COMMON_NS, "exp")
        target_prefix = aliases.fetch(target_namespace, prefix)
        ctx = Moxml::Context.new
        doc = ctx.create_document
        root = doc.create_element("xs:schema")
        attributes = {
          "targetNamespace" => target_namespace,
          "xmlns:#{prefix}" => target_namespace,
          "xmlns:xs" => XS,
          "xmlns:exp" => COMMON_NS,
          "elementFormDefault" =>
            active ? config.element_form_default : "unqualified",
          "attributeFormDefault" =>
            active ? config.attribute_form_default : "unqualified",
        }
        root.set_attributes(attributes)
        root.set_attributes("version" => config.schema_version) if
          active && config.schema_version
        doc.add_child(root)
        # inline_base: toolchains that cannot resolve xs:import from
        # an in-memory compilation get the base components inlined
        # (same content, local names); the default emits the
        # normative 7.7.4 import.
        if inline_base
          emit_external_schema_imports(doc, root, external_schema_locations)
          inline_base_components(doc, prefix)
        else
          root.add_child(import_node(doc, COMMON_NS, base_schema_location))
          emit_external_schema_imports(doc, root, external_schema_locations)
        end
        if active
          config.schema_includes.each do |include|
            root.add_child(schema_include_node(doc, include))
          end
        end
        if active && config.year_map?
          root.add_child(year_type_node(doc))
        end
        schema.types.to_a.each do |type|
          next if active && !config.type_kept?(type.id)

          node = defined_type_node(doc, schema, prefix, type, inline_base,
                                   config)
          root.add_child(node) if node
          if active
            instance_node = defined_type_instance_element_node(
              doc, schema, prefix, type, inline_base, config
            )
            root.add_child(instance_node) if instance_node
          end
        end
        if active
          emit_configured_object_types(doc, schema, prefix, inline_base, config,
                                       root)
          emit_anonymous_aggregate_elements(doc, schema, prefix, inline_base,
                                            config, root)
        end
        schema.entities.to_a.each do |entity|
          next if active && !config.entity_kept?(entity.id)

          implementation = active && config.implementation_for_entity(entity.id)
          implementation_type = nil
          if implementation
            declaration = implementation_declaration(
              implementation,
              namespaces: fragment_namespaces(config, schema, prefix),
              require_name: true,
            )
            implementation_type = declaration[:name]
            append_xml_fragment(
              doc, root, implementation,
              namespaces: fragment_namespaces(config, schema, prefix)
            )
          else
            nodes = entity_type_node(doc, schema, prefix, entity,
                                     inline_base, config)
            nodes = [nodes] unless nodes.is_a?(Array)
            nodes.each { |type_node| root.add_child(type_node) }
          end
          root.add_child(entity_element_node(doc, schema, prefix, entity,
                                             inline_base, config,
                                             type_name: implementation_type))
          if active && config.tag_values_for(entity.id)
            tag_source_elements(doc, prefix, entity, inline_base, config, root)
          end
        end
        if active
          emit_synthetic_entity_nodes(doc, schema, prefix, inline_base, config,
                                      root)
          emit_new_entity_nodes(doc, schema, prefix, inline_base, config, root)
        end
        uos_node(doc, schema, prefix, inline_base, config).each do |node|
          root.add_child(node)
        end
        apply_namespace_alias_renames(doc.to_xml, prefix, target_namespace,
                                      target_prefix, xs_prefix, exp_prefix,
                                      aliases)
      end

      # 10.2.18/8.7: namespace directives as URI => prefix aliases.
      def namespace_aliases(active)
        return {} unless active

        active.schema_namespaces.each_with_object({}) do |directive, result|
          next unless directive.uri && !directive.uri.empty?

          result[directive.uri] = directive.prefix.to_s
        end
      end

      # 8.7.1/8.7.3: namespace prefix aliases — rewrite generated xs:/
      # exp:/target prefixes and QName attribute values when a
      # namespace directive overrides them.
      # 8.7.1/8.7.3: namespace alias declarations plus prefix rewriting of
      # element tags and QName attribute values. The rewrite runs over the
      # serialized document because the leptris adapter crashes on
      # namespace mutation after element creation.
      QNAME_ATTRIBUTES = %w[
        type base ref itemType refer substitutionGroup fixed xpath
      ].freeze

      def apply_namespace_alias_renames(xml, prefix, target_namespace,
                                        target_prefix, xs_prefix, exp_prefix,
                                        aliases)
        extra = aliases.except(XS, COMMON_NS, target_namespace)
        mapping = {}
        mapping["xs"] = xs_prefix if xs_prefix != "xs"
        mapping["exp"] = exp_prefix if exp_prefix != "exp"
        mapping[prefix] = target_prefix if target_prefix != prefix &&
          prefix && !prefix.empty?
        return xml if mapping.empty? && extra.empty?

        result = xml.dup
        mapping.each do |old_prefix, new_prefix|
          uri = case old_prefix
                when "xs" then XS
                when "exp" then COMMON_NS
                else target_namespace
                end
          declaration = %(xmlns:#{old_prefix}="#{uri}")
          if new_prefix.empty? && uri == target_namespace
            result.sub!(declaration, %(xmlns="#{uri}"))
          elsif new_prefix.empty? ||
              result.include?(%(xmlns:#{new_prefix}="#{uri}"))
            result.sub!(/\s*#{Regexp.escape(declaration)}/, "")
          else
            result.sub!(declaration, %(xmlns:#{new_prefix}="#{uri}"))
          end
        end
        unless extra.empty?
          extra_decl = extra.map do |uri, ns_prefix|
            key = ns_prefix.empty? ? "xmlns" : "xmlns:#{ns_prefix}"
            %(#{key}="#{uri}")
          end.join(" ")
          result.sub!(/\A(<[^>]+?)(\s*\/?>)/m) { "#{Regexp.last_match(1)} #{extra_decl}#{Regexp.last_match(2)}" }
        end
        mapping.each do |old_prefix, new_prefix|
          replacement_prefix = new_prefix.empty? ? "" : "#{new_prefix}:"
          result.gsub!(/<(\/)?#{Regexp.escape(old_prefix)}:/) do
            "<#{Regexp.last_match(1)}#{replacement_prefix}"
          end
        end
        unless mapping.empty?
          pattern = /(\s(?:#{QNAME_ATTRIBUTES.join('|')})=")([^"]*)(")/
          result.gsub!(pattern) do
            head = Regexp.last_match(1)
            value = Regexp.last_match(2)
            tail = Regexp.last_match(3)
            "#{head}#{rewrite_qname_value(value, mapping)}#{tail}"
          end
        end
        result
      end

      def rewrite_qname_value(value, mapping)
        updated = value.to_s.dup
        mapping.each do |old_prefix, new_prefix|
          pattern = /(\A|[\s(\/|])#{Regexp.escape(old_prefix)}:/
          updated = updated.gsub(pattern) do
            "#{Regexp.last_match(1)}#{new_prefix}:"
          end
        end
        updated
      end

      def schema_include_node(doc, include)
        node = doc.create_element("xs:include")
        attributes = {}
        attributes["namespace"] = include.urn if include.urn
        attributes["schemaLocation"] = include.schema_location if
          include.schema_location
        node.set_attributes(attributes)
        node
      end

      # 8.5.3.3/8.5.3.4/10.3.7: generic (uosEntity/defaultObjectType)
      # and root (rootEntity/defaultRootObjectType) entity definitions,
      # additional objects and the container object carrier (10.3.7.3).
      def emit_configured_object_types(doc, schema, prefix, inline, config,
                                       root)
        config.additional_objects.each do |object|
          next if (config.generic_entity_name &&
            config.same_identifier?(object.name, config.generic_entity_name)) ||
            (config.root_entity_name &&
              config.same_identifier?(object.name, config.root_entity_name))

          if object.implementation
            append_xml_fragment(
              doc, root, object.implementation,
              namespaces: fragment_namespaces(config, schema, prefix)
            )
          else
            complex = doc.create_element("xs:complexType")
            complex.set_attributes("name" => object.name,
                                   "abstract" => "true")
            root.add_child(complex)
            element = doc.create_element("xs:element")
            element.set_attributes(
              "name" => object.name,
              "type" => "#{prefix}:#{object.name}",
              "abstract" => "true",
            )
            root.add_child(element)
          end
        end
        emit_generic_entity_node(doc, schema, prefix, inline, config, root)
        emit_root_entity_node(doc, schema, prefix, inline, config, root)
        if config.container_object
          emit_container_object_node(doc, schema, prefix, inline, config,
                                     root)
        end
      end

      def emit_generic_entity_node(doc, schema, prefix, inline, config, root)
        name = config.generic_entity_name
        return unless name

        additional = config.additional_object(name)
        if additional&.implementation
          append_xml_fragment(
            doc, root, additional.implementation,
            namespaces: fragment_namespaces(config, schema, prefix)
          )
        else
          complex = doc.create_element("xs:complexType")
          complex.set_attributes("name" => name)
          content = doc.create_element("xs:complexContent")
          extension = doc.create_element("xs:extension")
          extension.set_attributes("base" => exp_name("Entity", inline, prefix))
          added = if config.uos_entity&.name == name
                    config.uos_entity.added_attributes
                  else
                    []
                  end
          append_added_attributes(doc, extension, added)
          content.add_child(extension)
          complex.add_child(content)
          root.add_child(complex)
        end
        element = doc.create_element("xs:element")
        element.set_attributes(
          "name" => name,
          "type" => "#{prefix}:#{name}",
          "abstract" => "true",
          "substitutionGroup" => exp_name("Entity", inline, prefix),
        )
        root.add_child(element)
      end

      def emit_root_entity_node(doc, _schema, prefix, inline, config, root)
        name = config.root_entity_name
        return unless name
        return if name == config.generic_entity_name

        complex = doc.create_element("xs:complexType")
        complex.set_attributes("name" => name)
        content = doc.create_element("xs:complexContent")
        extension = doc.create_element("xs:extension")
        extension.set_attributes(
          "base" => generic_entity_type_ref(inline, prefix, config),
        )
        added = if config.root_entity&.name == name
                  config.root_entity.added_attributes
                else
                  []
                end
        append_added_attributes(doc, extension, added)
        content.add_child(extension)
        complex.add_child(content)
        root.add_child(complex)
        element = doc.create_element("xs:element")
        element.set_attributes(
          "name" => name,
          "type" => "#{prefix}:#{name}",
          "abstract" => "true",
          "substitutionGroup" => generic_entity_element_ref(inline, prefix,
                                                            config),
        )
        root.add_child(element)
      end

      def emit_container_object_node(doc, schema, prefix, inline, config, root)
        object = config.container_object
        name = object.name
        type_name = name
        if object.implementation
          namespaces = fragment_namespaces(config, schema, prefix)
          declaration = implementation_declaration(
            object.implementation, namespaces: namespaces, require_name: true
          )
          unless declaration[:kind] == :complex_type
            raise Expressir::UsageError,
                  "containerObject implementation must be an xs:complexType " \
                  "(10.3.7.3)"
          end
          reject_root_enumeration!(object.implementation,
                                   namespaces: namespaces)
          type_name = declaration[:name]
          append_xml_fragment(
            doc, root, object.implementation, namespaces: namespaces
          )
        else
          complex = doc.create_element("xs:complexType")
          complex.set_attributes("name" => name)
          content = doc.create_element("xs:complexContent")
          extension = doc.create_element("xs:extension")
          extension.set_attributes(
            "base" => inline ? "#{prefix}:uos_base" : "exp:uos",
          )
          content.add_child(extension)
          complex.add_child(content)
          root.add_child(complex)
        end
        element = doc.create_element("xs:element")
        element.set_attributes(
          "name" => name,
          "type" => "#{prefix}:#{type_name}",
          "abstract" => "true",
          "substitutionGroup" => inline ? "#{prefix}:uos_base" : "exp:uos",
        )
        root.add_child(element)
      end

      # 10.3.7.3: the containerObject implementation contains the
      # complete XML implementation of the replacement type "except for
      # the enumeration of all root elements". The derived context uos
      # complexType supplies that root-element choice (uos_node), so an
      # implementation that itself enumerates root elements is rejected
      # instead of silently duplicating the split.
      def reject_root_enumeration!(fragment, namespaces: {})
        document = parse_fragment_document(fragment, namespaces: namespaces)
        type_node = document.root.children.grep(Moxml::Element).first
        choices = type_node.children.grep(Moxml::Element).flat_map do |child|
          if CONTENT_DERIVATIONS.include?(child.name)
            child.children.grep(Moxml::Element).flat_map do |derivation|
              derivation.children.grep(Moxml::Element)
                .select { |node| node.name == "choice" }
            end
          elsif child.name == "choice"
            [child]
          else
            []
          end
        end
        return if choices.empty?

        raise Expressir::UsageError,
              "containerObject implementation must not enumerate root " \
              "elements (10.3.7.3); the derived schema supplies the " \
              "root-element enumeration"
      end

      def append_added_attributes(doc, extension, added_attributes)
        Array(added_attributes).each do |added|
          attribute = doc.create_element("xs:attribute")
          attributes = (added.attributes || {}).dup
          attributes["name"] ||= added.name if added.name
          attribute.set_attributes(attributes)
          extension.add_child(attribute)
        end
      end

      # 8.5.3.3/10.3.7: the generic entity type/element refs used as
      # extension bases and substitution group heads.
      def generic_entity_type_ref(inline, prefix, config)
        name = active_configuration(config)&.generic_entity_name
        return exp_name("Entity", inline, prefix) unless name

        "#{prefix}:#{name}"
      end

      def generic_entity_element_ref(inline, prefix, config)
        name = active_configuration(config)&.generic_entity_name
        return exp_name("Entity", inline, prefix) unless name

        "#{prefix}:#{name}"
      end

      # The unit-of-serialization carrier element ref: containerObject
      # name (10.3.7.3) when configured, otherwise exp:uos (inline
      # uos_base).
      def carrier_ref(inline, prefix, config)
        object = active_configuration(config)&.container_object
        return "#{prefix}:#{object.name}" if object

        inline ? "#{prefix}:uos_base" : "exp:uos"
      end

      # The carrier complexType ref used as the context uos extension
      # base: the containerObject implementation's declared type name
      # (10.3.7.3; the name attribute may differ from the element name),
      # otherwise exp:uos (inline uos_base).
      def carrier_type_ref(inline, prefix, config, schema: nil)
        object = active_configuration(config)&.container_object
        if object
          return "#{prefix}:#{container_object_type_name(config, prefix, schema)}"
        end

        inline ? "#{prefix}:uos_base" : "exp:uos"
      end

      def container_object_type_name(config, prefix, schema = nil)
        object = active_configuration(config)&.container_object
        return nil unless object
        return object.name unless object.implementation

        implementation_declaration(
          object.implementation,
          namespaces: fragment_namespaces(config, schema, prefix),
          require_name: true,
        )[:name]
      end

      # 7.4.3/8.4.3: the instance element declaration for a defined
      # data type (wrapper element for simple/enum, extension of the
      # complexType for aggregates).
      def defined_type_instance_element_node(doc, _schema, prefix, type,
                                            inline, config)
        info = TypeInfo.resolve(_schema, type.underlying_type,
                                type_ids: [type.id]).dup
        info.defined_type = type
        name = mapped(type.id, config, :type)
        node = doc.create_element("xs:element")
        group_ref = lambda do |parent|
          group = doc.create_element("xs:attributeGroup")
          group.set_attributes(
            "ref" => exp_name("instanceAttributes", inline, prefix),
          )
          parent.add_child(group)
        end
        if info.simple? || info.enumeration?
          node.set_attributes("name" => "#{name}-wrapper", "nillable" => "true")
          complex = doc.create_element("xs:complexType")
          simple_content = doc.create_element("xs:simpleContent")
          extension = doc.create_element("xs:extension")
          extension.set_attributes("base" => "#{prefix}:#{name}")
          group_ref.call(extension)
          simple_content.add_child(extension)
          complex.add_child(simple_content)
          node.add_child(complex)
          node
        elsif info.aggregate?
          node.set_attributes("name" => name, "nillable" => "true")
          complex = doc.create_element("xs:complexType")
          content = doc.create_element("xs:complexContent")
          extension = doc.create_element("xs:extension")
          extension.set_attributes("base" => "#{prefix}:#{name}")
          group_ref.call(extension)
          content.add_child(extension)
          complex.add_child(content)
          node.add_child(complex)
          node
        end
      end

      # 8.5.11: dynamic subtype elements for tag-source/tag-values.
      def tag_source_elements(doc, prefix, entity, _inline, config, root)
        entity_name = mapped(entity.id, config, :entity)
        config.tag_values_for(entity.id).each do |value|
          element = doc.create_element("xs:element")
          attributes = {
            "name" => value,
            "type" => "#{prefix}:#{entity_name}",
            "nillable" => "true",
          }
          if inheritance_applies?(entity, config)
            attributes["block"] = "extension restriction"
            attributes["substitutionGroup"] = "#{prefix}:#{entity_name}"
          else
            attributes["block"] = "#all"
          end
          element.set_attributes(attributes)
          root.add_child(element)
        end
      end

      # 10.3.3.1/8.5.4.5: synthetic entity types.
      def emit_synthetic_entity_nodes(doc, schema, prefix, inline, config,
                                      root)
        config.synthetic_directives.each do |directive|
          entities = directive.synthetic.to_s.split(/\s+/).reject(&:empty?)
            .filter_map { |id| TypeInfo.find_entity(schema, id) }
          next if entities.empty?

          name = directive.name || entities.map do |entity|
            mapped(entity.id, config, :entity)
          end.join("-")
          specs = synthetic_attribute_specs(doc, schema, prefix, entities,
                                            inline, config)
          complex = doc.create_element("xs:complexType")
          complex.set_attributes("name" => name)
          configured_complex_content_body(
            doc, prefix, complex, specs, inline,
            base: generic_entity_type_ref(inline, prefix, config)
          )
          root.add_child(complex)
          element = doc.create_element("xs:element")
          element.set_attributes(
            "name" => name,
            "type" => "#{prefix}:#{name}",
            "nillable" => "true",
            "block" => "#all",
            "substitutionGroup" => generic_entity_element_ref(inline, prefix,
                                                              config),
          )
          root.add_child(element)
        end
      end

      def synthetic_attribute_specs(doc, schema, prefix, entities, inline, config)
        seen = {}
        specs = []
        entities.each do |entity|
          entity_ids = [entity.id] +
            Array(entity.supertype_closure).map(&:id)
          closure_attributes(entity).each do |attribute|
            key = attribute.id&.safe_downcase
            next if key && seen[key]

            seen[key] = true
            next unless config.attribute_kept?(
              attribute_id: attribute.id, entity_ids: entity_ids,
            )

            spec = configured_accessor_spec(doc, schema, prefix, attribute,
                                            entity_ids, inline, config)
            specs << spec if spec
          end
        end
        specs
      end

      # 10.3.3.2: new entity types (new="true").
      def emit_new_entity_nodes(doc, schema, prefix, inline, config, root)
        config.new_entity_directives.each do |directive|
          select = directive.select.to_s.split(/\s+/).reject(&:empty?)
          base_entity = select.length == 1 &&
            TypeInfo.find_entity(schema, select.first)
          unless base_entity
            raise Expressir::UsageError,
                  "entity new=\"true\" name '#{directive.name}' requires a " \
                  "single select entity (10.3.3.2)"
          end

          base_entity_ids = [base_entity.id] +
            Array(base_entity.supertype_closure).map(&:id)
          specs = directive.attributes.filter_map do |attribute_directive|
            attribute = new_entity_attribute(
              schema, base_entity, directive, attribute_directive
            )
            next unless attribute

            configured_accessor_spec(doc, schema, prefix, attribute,
                                     base_entity_ids + [directive.name],
                                     inline, config)
          end
          complex = doc.create_element("xs:complexType")
          complex.set_attributes("name" => directive.name)
          base = if directive.map
                   if directive.map.include?(":")
                     directive.map
                   else
                     "#{prefix}:#{directive.map}"
                   end
                 else
                   generic_entity_type_ref(inline, prefix, config)
                 end
          configured_complex_content_body(doc, prefix, complex, specs, inline,
                                          base: base)
          root.add_child(complex)
          element = doc.create_element("xs:element")
          element.set_attributes(
            "name" => directive.name,
            "type" => "#{prefix}:#{directive.name}",
            "nillable" => "true",
            "substitutionGroup" => generic_entity_element_ref(inline, prefix,
                                                              config),
          )
          root.add_child(element)
        end
      end

      def new_entity_attribute(_schema, base_entity, _entity_directive,
                               attribute_directive)
        if attribute_directive.new
          return Model::Declarations::Attribute.new(
            id: attribute_directive.name,
            kind: Model::Declarations::Attribute::EXPLICIT,
            optional: false,
            type: Model::DataTypes::String.new,
          )
        end

        token = attribute_directive.select.to_s.split(".").last
        closure_attributes(base_entity).find do |attribute|
          attribute.id&.safe_downcase == token&.safe_downcase
        end
      end

      # implementation / ref fragments (10.2.19/10.2.21): verbatim XML
      # Schema fragments copied from the configuration value.
      def append_xml_fragment(doc, parent, fragment, namespaces: {})
        wrapped = parse_fragment_document(fragment, namespaces: namespaces)
        wrapped.root.children.grep(Moxml::Element).each do |child|
          parent.add_child(clone_element(doc, child))
        end
      end

      # 10.2.21/10.3.7.3: parses an implementation XML Schema type
      # specification. The value shall be a single xs:complexType or
      # xs:simpleType definition; returns its kind and declared name.
      #
      # Entity and containerObject implementations must be named (the
      # name by which the data type is identified is referenced by the
      # derived instance/carrier element declarations; 10.2.21 NOTE).
      def implementation_declaration(fragment, namespaces: {},
                                     require_name: false)
        document = parse_fragment_document(fragment, namespaces: namespaces)
        children = document.root.children.grep(Moxml::Element)
        if children.length != 1
          raise Expressir::UsageError,
                "implementation must be a single xs:complexType or " \
                "xs:simpleType definition (10.2.21)"
        end

        child = children.first
        kind = { "complexType" => :complex_type,
                 "simpleType" => :simple_type }[child.name]
        unless kind
          raise Expressir::UsageError,
                "implementation must be an xs:complexType or xs:simpleType " \
                "definition (10.2.21), got '#{child.name}'"
        end

        name = child.attribute("name")&.value
        name = nil if name.nil? || name.empty?
        if require_name && name.nil?
          raise Expressir::UsageError,
                "implementation type definition must declare a name (10.2.21 NOTE)"
        end

        { kind: kind, name: name }
      end

      def parse_fragment_document(fragment, namespaces: {})
        ns = { "xs" => XS, "exp" => COMMON_NS }.merge(namespaces || {})
        declarations = ns.map do |prefix, uri|
          "xmlns:#{prefix}=\"#{uri}\""
        end.join(" ")
        Moxml::Context.new.parse(
          "<__fragment #{declarations}>#{fragment}</__fragment>",
        )
      rescue Moxml::ParseError => e
        raise Expressir::UsageError,
              "implementation is not a well-formed XML Schema fragment " \
              "(10.2.21): #{e.message}"
      end

      def fragment_namespaces(config, schema, prefix)
        active = active_configuration(config)
        namespaces = {}
        target = active&.target_namespace ||
          (schema ? P28.default_target_namespace(schema.id) : nil)
        namespaces[prefix] = target if prefix && !prefix.empty? && target
        active&.schema_namespaces&.each do |directive|
          next unless directive.prefix && !directive.prefix.empty? &&
            directive.uri

          namespaces[directive.prefix] = directive.uri
        end
        namespaces
      end

      def clone_element(doc, source)
        name = if source.namespace_prefix
                 "#{source.namespace_prefix}:#{source.name}"
               else
                 source.name
               end
        node = doc.create_element(name)
        attributes = source.attributes.each_with_object({}) do |attribute, result|
          prefix = attribute.namespace&.prefix
          key = if prefix && !prefix.empty?
                  "#{prefix}:#{attribute.name}"
                else
                  attribute.name
                end
          result[key] = attribute.value
        end
        node.set_attributes(attributes) unless attributes.empty?
        elements = source.children.grep(Moxml::Element)
        text = source.children.grep_v(Moxml::Element).map(&:text).join
        node.content = text unless text.empty?
        elements.each { |child| node.add_child(clone_element(doc, child)) }
        node
      end

      # 10.2.15/8.5.4: the inheritance mapping applies to an entity when
      # inheritance="true" and it has at most one immediate supertype.
      def inheritance_applies?(entity, config)
        return false unless active_configuration(config)
        return false unless config.inheritance_for([entity.id])

        immediate_supertype_ids(entity).length <= 1
      end

      def immediate_supertype_ids(entity)
        Array(entity.subtype_of).filter_map do |reference|
          if reference.respond_to?(:id)
            reference.id
          elsif reference.respond_to?(:base_path) && reference.base_path
            reference.base_path.to_s.split(".").last
          else
            reference.to_s
          end
        end
      end

      def immediate_supertypes(entity, schema)
        ids = immediate_supertype_ids(entity)
        return ids if schema.nil?

        ids.filter_map { |id| TypeInfo.find_entity(schema, id) }
      end

      def effective_inheritance_base(doc_schema, entity, config, prefix, _inline)
        ids = immediate_supertype_ids(entity)
        return nil if ids.empty?

        supertype = TypeInfo.find_entity(doc_schema, ids.first)
        return nil unless supertype
        return nil unless inheritance_applies?(entity, config)
        return nil unless inheritance_applies?(supertype, config)

        "#{prefix}:#{mapped(supertype.id, config, :entity)}"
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
        node.set_attributes("namespace" => namespace)
        node.set_attributes("schemaLocation" => location) if location
        node
      end

      # 10.2.19/10.2.21/10.3.7.3: explicit xs:import declarations for
      # user-supplied external XML Schema documents (namespace URI =>
      # schemaLocation).
      def emit_external_schema_imports(doc, root, locations)
        return if locations.nil? || locations.empty?

        locations.sort_by { |namespace, _| namespace.to_s }.each do |namespace, location|
          next if namespace.nil? || namespace.to_s.empty?

          root.add_child(import_node(doc, namespace.to_s, location))
        end
      end

      # 10.2.13.2: the xs:year extension target-namespace simpleType
      # (see Expressir::P28::Year).
      def year_type_node(doc)
        node = doc.create_element("xs:simpleType")
        node.set_attributes("name" => Year::TYPE_NAME)
        restriction = doc.create_element("xs:restriction")
        restriction.set_attributes("base" => "xs:string")
        pattern = doc.create_element("xs:pattern")
        pattern.set_attributes("value" => Year::LEXICAL_PATTERN)
        restriction.add_child(pattern)
        node.add_child(restriction)
        node
      end

      # 10.2.13.2: resolves a map value to the emitted XML Schema QName;
      # xs:year is the expressir extension simpleType in the target
      # namespace, other map values are the requested XML Schema types.
      def mapped_type_name(map, prefix)
        return map unless map == "xs:year"

        prefix && !prefix.empty? ? "#{prefix}:#{Year::TYPE_NAME}" : Year::TYPE_NAME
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
          return simple_type_node(doc, prefix, name,
                                  mapped_type_name(map, prefix))
        end

        notation = config.notation_for(type_ids: info.type_ids)
        if notation && info.simple? && info.kind == :string
          base = configured_simple_type_name(schema, underlying_info, inline,
                                             config, prefix: prefix)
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
                                             config, prefix: prefix)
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
        if base&.aggregate?
          return configured_nested_aggregate_type_node(
            doc, schema, prefix, name, info, inline, config
          )
        end

        tagless = config.tagless_for(
          type_ids: info.type_ids,
          default: default_tagless?(info, config),
        )
        if tagless
          return entity_refs_type_node(doc, name) if base.entity?

          item_type = configured_simple_type_name(schema, base, inline,
                                                  config, prefix: prefix)
          return simple_list_node(doc, name, item_type)
        end

        sequence_of_elements_type_node(doc, schema, prefix, name, base,
                                       inline, config)
      end

      # 8.2.2.4: nested aggregate data types (sequence-of-rows or
      # multi-dimensional array).
      # rubocop:disable-next Metrics/ParameterLists
      def configured_nested_aggregate_type_node(doc, schema, prefix, name,
                                                info, inline, config,
                                                entity_ids: [],
                                                attribute_id: nil)
        flatten = config.flatten_for(
          type_ids: info.type_ids, entity_ids: entity_ids,
          attribute_id: attribute_id
        )
        node = doc.create_element("xs:complexType")
        node.set_attributes("name" => name) if name
        ref = if flatten || TypeInfo.array_of_array?(info)
                instance_element_ref(schema, TypeInfo.deepest_base_info(info),
                                     prefix, inline, config)
              else
                custom = config.aggregate_name_for(
                  attribute_id: attribute_id, entity_ids: entity_ids, depth: 0,
                )
                if custom
                  "#{prefix}:#{custom}"
                else
                  instance_element_ref(schema, info.base, prefix, inline,
                                       config)
                end
              end
        sequence = doc.create_element("xs:sequence")
        component = doc.create_element("xs:element")
        component.set_attributes(
          "ref" => ref, "minOccurs" => "0", "maxOccurs" => "unbounded",
        )
        sequence.add_child(component)
        node.add_child(sequence)
        add_aggregate_attributes(doc, node, ref)
        node
      end

      def add_aggregate_attributes(doc, node, item_ref)
        ref_attr = doc.create_element("xs:attribute")
        ref_attr.set_attributes("name" => "ref", "type" => "xs:IDREF",
                                "use" => "optional")
        node.add_child(ref_attr)
        size_attr = doc.create_element("xs:attribute")
        size_attr.set_attributes("name" => "arraySize", "type" => "xs:string",
                                 "use" => "optional")
        node.add_child(size_attr)
        item_attr = doc.create_element("xs:attribute")
        item_attr.set_attributes("name" => "itemType", "fixed" => item_ref)
        node.add_child(item_attr)
      end

      # 8.4.2: anonymous aggregate instance element declarations
      # (Seq-*) referenced by double-tag, type-tag, attribute-content
      # and nested aggregate occurrences.
      def emit_anonymous_aggregate_elements(doc, schema, prefix, inline,
                                            config, root)
        collect_anonymous_aggregates(schema, config).each do |info|
          node = anonymous_aggregate_element_node(doc, schema, prefix, info,
                                                  inline, config)
          root.add_child(node) if node
        end
        collect_named_aggregates(schema, config).each do |entry|
          name, info, entity_ids, attribute_id, depth = entry
          node = anonymous_aggregate_element_node(
            doc, schema, prefix, info, inline, config,
            name_override: name, entity_ids: entity_ids,
            attribute_id: attribute_id, aggregate_depth: depth + 1
          )
          root.add_child(node) if node
        end
      end

      def collect_named_aggregates(schema, config)
        result = []
        Array(schema.entities).each do |entity|
          next unless config.entity_kept?(entity.id)

          entity_ids = [entity.id] +
            Array(entity.supertype_closure).map(&:id)
          closure_attributes(entity).each do |attribute|
            next unless config.attribute_kept?(
              attribute_id: attribute.id, entity_ids: entity_ids,
            )

            info = TypeInfo.resolve(schema, attribute.type)
            collect_named_aggregate_chain(
              config, info, result, entity_ids: entity_ids,
                                    attribute_id: attribute.id
            )
          end
        end
        Array(schema.types).each do |type|
          next unless config.type_kept?(type.id)

          info = TypeInfo.resolve(schema, type.underlying_type,
                                  type_ids: [type.id]).dup
          info.defined_type = type
          next unless info.aggregate?

          collect_named_aggregate_chain(config, info, result,
                                        type_ids: [type.id])
        end
        result.uniq { |entry| entry[0].downcase }
      end

      def collect_named_aggregate_chain(config, info, result, entity_ids: [],
                                        attribute_id: nil, type_ids: [])
        depth = 0
        loop do
          name = config.aggregate_name_for(
            attribute_id: attribute_id, entity_ids: entity_ids,
            type_ids: type_ids, depth: depth
          )
          break unless name

          inner = info
          (depth + 1).times { inner = inner.base if inner&.aggregate? }
          break unless inner&.aggregate?

          result << [name, inner, entity_ids, attribute_id, depth]
          depth += 1
        end
      end

      def collect_anonymous_aggregates(schema, config)
        infos = []
        Array(schema.entities).each do |entity|
          next unless config.entity_kept?(entity.id)

          entity_ids = [entity.id] +
            Array(entity.supertype_closure).map(&:id)
          closure_attributes(entity).each do |attribute|
            next unless config.attribute_kept?(
              attribute_id: attribute.id, entity_ids: entity_ids,
            )

            collect_aggregate_infos(TypeInfo.resolve(schema, attribute.type),
                                    infos)
          end
        end
        Array(schema.types).each do |type|
          next unless config.type_kept?(type.id)

          info = TypeInfo.resolve(schema, type.underlying_type,
                                  type_ids: [type.id]).dup
          info.defined_type = type
          collect_aggregate_infos(info&.base, infos) if info&.aggregate?
        end
        Array(schema.entities).each do |entity|
          next unless config.entity_kept?(entity.id)

          inverse_attributes(entity).each do |inverse_attribute|
            next unless config.inverse_attribute_kept?(
              entity.id, inverse_attribute.id
            )

            collect_aggregate_infos(
              TypeInfo.resolve(schema, inverse_attribute.type), infos
            )
          end
        end
        config.invert_directives.each do |entry|
          inverse = entry[:inverse]
          next unless inverse.max_occurs != 1

          owner = TypeInfo.find_entity(schema, inverse.invert.to_s.split(".").first)
          next unless owner

          type = Model::DataTypes::Set.new(
            base_type: Model::References::SimpleReference.new(id: owner.id),
          )
          collect_aggregate_infos(TypeInfo.resolve(schema, type), infos)
        end
        infos.uniq do |info|
          TypeInfo.aggregate_instance_element_name(info, config)
        end
      end

      def collect_aggregate_infos(info, infos)
        return unless info&.aggregate?

        infos << info unless info.defined_type
        collect_aggregate_infos(info.base, infos)
      end

      # rubocop:disable-next Metrics/ParameterLists
      def anonymous_aggregate_element_node(doc, schema, prefix, info, inline,
                                           config, name_override: nil,
                                           entity_ids: [], attribute_id: nil,
                                           aggregate_depth: 0)
        name = name_override ||
          TypeInfo.aggregate_instance_element_name(info, config)
        base = info.base
        element = doc.create_element("xs:element")
        element.set_attributes("name" => name, "nillable" => "true")
        complex = doc.create_element("xs:complexType")
        group = lambda do |parent|
          group_node = doc.create_element("xs:attributeGroup")
          group_node.set_attributes(
            "ref" => exp_name("instanceAttributes", inline, prefix),
          )
          parent.add_child(group_node)
        end
        if base.aggregate?
          flatten = config.flatten_for(
            type_ids: info.type_ids, entity_ids: entity_ids,
            attribute_id: attribute_id, aggregate_depth: aggregate_depth
          )
          target = if flatten || TypeInfo.array_of_array?(info)
                     TypeInfo.deepest_base_info(info)
                   else
                     base
                   end
          ref = instance_element_ref(schema, target, prefix, inline, config)
          add_ref_sequence(doc, complex, ref)
          group.call(complex)
          add_aggregate_attributes(doc, complex, ref)
        elsif config.tagless_for(
          type_ids: info.type_ids, entity_ids: entity_ids,
          attribute_id: attribute_id, aggregate_depth: aggregate_depth,
          default: default_tagless?(info, config)
        )
          simple_content = doc.create_element("xs:simpleContent")
          extension = doc.create_element("xs:extension")
          extension.set_attributes("base" => "xs:string")
          group.call(extension)
          if base.entity?
            add_aggregate_attributes(
              doc, extension,
              instance_element_ref(schema, base, prefix, inline, config)
            )
          else
            item = configured_simple_type_name(schema, base, inline, config,
                                               prefix: prefix)
            add_aggregate_attributes(doc, extension, item)
          end
          simple_content.add_child(extension)
          complex.add_child(simple_content)
        else
          ref = instance_element_ref(schema, base, prefix, inline, config)
          add_ref_sequence(doc, complex, ref)
          group.call(complex)
          add_aggregate_attributes(doc, complex, ref)
        end
        element.add_child(complex)
        element
      end

      def add_ref_sequence(doc, complex, ref)
        sequence = doc.create_element("xs:sequence")
        component = doc.create_element("xs:element")
        component.set_attributes(
          "ref" => ref, "minOccurs" => "0", "maxOccurs" => "unbounded",
        )
        sequence.add_child(component)
        complex.add_child(sequence)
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
                                       declaring_entity: nil,
                                       aggregate_depth: 0)
        config.tagless_for(
          type_ids: info.type_ids, entity_ids: entity_ids,
          attribute_id: attribute_id,
          declaring_entity: declaring_entity,
          aggregate_depth: aggregate_depth,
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
        elsif info.defined_type || info.aggregate? || info.enumeration?
          map = info.simple? ? config.map_for(type_ids: info.type_ids) : nil
          name = TypeInfo.instance_element_name(info, config, map: map)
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
        chain = inheritance_mapping_chain(schema, entity, config)
        if chain.empty?
          return configured_inheritance_free_entity_type_node(
            doc, schema, prefix, entity, inline, config
          )
        end

        configured_inheritance_entity_type_nodes(
          doc, schema, prefix, entity, inline, config, chain
        )
      end

      # 8.5.4.1: inheritance-free complexType (xs:all over the supertype
      # closure), also used at a connection point whose immediate
      # supertype is not inheritance-mapped (8.5.4).
      def configured_inheritance_free_entity_type_node(doc, schema, prefix,
                                                       entity, inline, config)
        node = doc.create_element("xs:complexType")
        node.set_attributes("name" => mapped(entity.id, config, :entity))
        node.set_attributes("abstract" => "true") if entity.abstract
        entity_ids = [entity.id] +
          Array(entity.supertype_closure).map(&:id)
        specs = configured_entity_specs(doc, schema, prefix, entity, entity_ids,
                                        closure_attributes(entity), inline,
                                        config)
        specs.concat(
          configured_inverse_specs(doc, schema, prefix, entity, inline, config),
        )
        validate_configured_spec_names!(specs, entity)
        apply_facet(node, config.facet_for(entity.id))
        simple = specs.find { |spec| spec[:mode] == :simple_content }
        if simple
          configured_simple_content_body(doc, node, specs, simple)
        else
          configured_complex_content_body(
            doc, prefix, node, specs, inline,
            base: entity_base_type_ref(entity, config, prefix, inline)
          )
        end
        node
      end

      # 10.2.15/8.5.4: the ancestor chain (root first) of entities using
      # the inheritance mapping; empty for the inheritance-free mapping
      # (including a connection point whose immediate supertype does
      # not use inheritance, 8.5.4).
      def inheritance_mapping_chain(schema, entity, config)
        return [] unless active_configuration(config)
        return [] unless inheritance_applies?(entity, config)

        ids = immediate_supertype_ids(entity)
        return [entity] if ids.empty?
        return [] if ids.length > 1

        supertype = TypeInfo.find_entity(schema, ids.first)
        return [] unless supertype

        base = inheritance_mapping_chain(schema, supertype, config)
        base.empty? ? [] : base + [entity]
      end

      # 4.2: conformance class 2 requires generate-keys="true"; the
      # default (generate-keys="false") is class 1, where the 8.5.4
      # exception ignores redeclared attributes.
      def conformance_class2?(config)
        active_configuration(config)&.generate_keys? == true
      end

      def configured_inheritance_entity_type_nodes(doc, schema, prefix, entity,
                                                   inline, config, chain)
        levels = []
        chain[0...-1].each do |ancestor|
          result = apply_entity_inheritance(levels, doc, schema, prefix,
                                            ancestor, inline, config)
          if result[:simple_content]
            return configured_inheritance_free_entity_type_node(
              doc, schema, prefix, entity, inline, config
            )
          end
          levels = result[:levels]
        end

        result = apply_entity_inheritance(levels, doc, schema, prefix, entity,
                                          inline, config)
        if result[:simple_content]
          return configured_inheritance_free_entity_type_node(
            doc, schema, prefix, entity, inline, config
          )
        end

        extension_specs = result[:extension_groups].flat_map { |g| g[:specs] }
        case result[:kind]
        when :extension
          [build_extension_entity_type_node(
            doc, schema, prefix, entity, inline, config, chain,
            extension_specs
          )]
        when :restriction
          restriction_entity_type_node(
            doc, schema, prefix, entity, inline, config, chain,
            result[:levels], result[:redeclared_groups]
          )
        when :restriction_extension
          intermediate = doc.create_element("xs:complexType")
          intermediate.set_attributes(
            "name" => "#{mapped(entity.id, config, :entity)}-temp",
            "abstract" => "true",
          )
          base = inheritance_supertype_ref(chain, config, prefix)
          intermediate.add_child(
            restriction_type_body(doc, result[:levels], base),
          )
          final_node = build_extension_entity_type_node(
            doc, schema, prefix, entity, inline, config, chain,
            extension_specs,
            base_override: "#{prefix}:#{mapped(entity.id, config, :entity)}-temp"
          )
          [intermediate, final_node]
        else
          raise Expressir::Error,
                "unknown inheritance derivation for '#{entity.id}'"
        end
      end

      # 8.5.4.3: redeclarations-only type - a restriction of the
      # supertype complexType containing all supertype accessor
      # elements (unchanged and redeclared) and the redeclared
      # accessor attributes. The restriction type carries the entity's
      # identifier: the clause form and example name it "identifier"
      # (the bullet's "-temp" suffix conflicts with both and is the
      # 8.5.4.4 intermediate-type convention).
      # rubocop:disable-next Metrics/ParameterLists
      def restriction_entity_type_node(doc, _schema, prefix, entity, _inline,
                                       config, chain, levels,
                                       redeclared_groups)
        node = doc.create_element("xs:complexType")
        attrs = { "name" => mapped(entity.id, config, :entity) }
        attrs["abstract"] = "true" if entity.abstract
        node.set_attributes(attrs)
        validate_configured_spec_names!(
          redeclared_groups.flat_map { |g| g[:specs] }, entity
        )
        apply_facet(node, config.facet_for(entity.id))
        base = inheritance_supertype_ref(chain, config, prefix)
        node.add_child(restriction_type_body(doc, levels, base))
        [node]
      end

      # rubocop:disable-next Metrics/ParameterLists
      def build_extension_entity_type_node(doc, _schema, prefix, entity, inline,
                                           config, chain, specs,
                                           base_override: nil)
        node = doc.create_element("xs:complexType")
        attrs = { "name" => mapped(entity.id, config, :entity) }
        attrs["abstract"] = "true" if entity.abstract
        node.set_attributes(attrs)
        validate_configured_spec_names!(specs, entity)
        apply_facet(node, config.facet_for(entity.id))
        base = base_override || inheritance_base_ref(chain, entity, config,
                                                     prefix, inline)
        configured_complex_content_body(doc, prefix, node, specs, inline,
                                        base: base, sequence: true)
        node
      end

      def inheritance_base_ref(chain, entity, config, prefix, inline)
        if chain.length >= 2
          supertype = chain[-2]
          return "#{prefix}:#{mapped(supertype.id, config, :entity)}"
        end

        entity_base_type_ref(entity, config, prefix, inline)
      end

      def inheritance_supertype_ref(chain, config, prefix)
        supertype = chain[-2]
        "#{prefix}:#{mapped(supertype.id, config, :entity)}"
      end

      # 8.5.4.2/8.5.4.3/8.5.4.4 and the 8.5.4 class-1 exception: the
      # levels contributed by one chain entity.
      def apply_entity_inheritance(levels, doc, schema, prefix, entity,
                                   inline, config)
        data = inheritance_entity_entries(doc, schema, prefix, entity, inline,
                                          config)
        derivation = inheritance_derivation_case(data, config)
        if derivation[:kind] == :extension
          groups = extension_groups_for(doc, schema, prefix, entity, data,
                                        derivation[:additional], inline, config)
          return {
            levels: levels + [{ entity: entity, groups: groups }],
            kind: :extension,
            extension_groups: groups,
            redeclared_groups: [],
            simple_content: groups.flat_map { |g| g[:specs] }
                .any? { |spec| spec[:mode] == :simple_content },
          }
        end

        substituted, redeclared_groups, orphans =
          substitute_redeclared_groups(
            levels, doc, schema, prefix, entity, data,
            derivation[:redeclared], inline, config
          )
        removed = remove_renamed_groups(substituted, derivation[:renamed])
        extension_entries = derivation[:renamed] +
          derivation[:additional] + orphans
        has_inverse = !data[:inverse_specs].empty?
        pure_restriction = derivation[:kind] == :restriction &&
          extension_entries.empty? && !has_inverse
        if pure_restriction
          specs = redeclared_groups.flat_map { |g| g[:specs] }
          return {
            levels: removed,
            kind: :restriction,
            extension_groups: [],
            redeclared_groups: redeclared_groups,
            simple_content: specs.any? { |s| s[:mode] == :simple_content },
          }
        end

        groups = extension_groups_for(doc, schema, prefix, entity, data,
                                      extension_entries, inline, config)
        specs = groups.flat_map { |g| g[:specs] } +
          redeclared_groups.flat_map { |g| g[:specs] }
        {
          levels: removed,
          kind: :restriction_extension,
          extension_groups: groups,
          redeclared_groups: redeclared_groups,
          simple_content: specs.any? { |s| s[:mode] == :simple_content },
        }
      end

      def inheritance_entity_entries(doc, schema, prefix, entity, inline,
                                     config)
        entity_ids = [entity.id] +
          Array(entity.supertype_closure).map(&:id)
        tag_source = config.tag_source_for(entity.id)
        entries = direct_explicit_attributes(entity).map do |attribute|
          redeclaration = redeclaration_info(entity, attribute)
          declaring = declaring_entity_for(entity, attribute)
          declaring_id = declaring ? declaring.id : entity.id
          mapped = config.attribute_kept?(
            attribute_id: attribute.id, entity_ids: entity_ids,
          ) && config.inverted_attribute_kept?(declaring_id, attribute.id)
          {
            attribute: attribute,
            redeclaration: redeclaration,
            mapped: mapped,
            tag_source: tag_source&.casecmp?(attribute.id.to_s),
          }
        end
        {
          entity: entity,
          entity_ids: entity_ids,
          entries: entries,
          inverse_specs: configured_inverse_specs(
            doc, schema, prefix, entity, inline, config
          ),
        }
      end

      def inheritance_derivation_case(data, config)
        entries = data[:entries]
        mapped_redeclared = entries.select do |entry|
          entry[:mapped] && entry[:redeclaration]
        end
        mapped_additional = entries.select do |entry|
          entry[:mapped] && entry[:redeclaration].nil?
        end
        if mapped_redeclared.empty? || !conformance_class2?(config)
          return {
            kind: :extension,
            additional: mapped_additional,
            redeclared: [],
            renamed: [],
          }
        end

        renamed, same = mapped_redeclared.partition do |entry|
          entry[:redeclaration][:renamed]
        end
        has_extra = mapped_additional.any? ||
          !data[:inverse_specs].empty?
        if !has_extra && renamed.empty?
          { kind: :restriction, additional: [], redeclared: same,
            renamed: [] }
        else
          { kind: :restriction_extension, additional: mapped_additional,
            redeclared: same, renamed: renamed }
        end
      end

      def extension_groups_for(doc, schema, prefix, entity, data, entries,
                               inline, config)
        groups = entries.filter_map do |entry|
          inheritance_attribute_group(doc, schema, prefix, entity,
                                      data[:entity_ids], entry, inline, config)
        end
        unless data[:inverse_specs].empty?
          groups << {
            attribute: nil,
            owning_entity: entity,
            specs: data[:inverse_specs],
            redeclared: false,
          }
        end
        groups
      end

      def inheritance_attribute_group(doc, schema, prefix, entity, entity_ids,
                                      entry, inline, config)
        attribute = entry[:attribute]
        info = TypeInfo.resolve(schema, attribute.type)
        declaring = declaring_entity_for(entity, attribute)
        declaring_id = declaring ? declaring.id : entity.id
        forced_content = if config.inversion_for(declaring_id, attribute.id)
                           "ref"
                         end
        exp_attribute = config.exp_attribute_for(
          type_kind: info.entity? ? :entity : :other,
          entity_ids: entity_ids, attribute_id: attribute.id
        )
        representation = applied_representation(exp_attribute, info, config)
        specs = []
        if representation == "no-tag"
          expanded = expand_no_tag_specs(doc, schema, prefix, entity,
                                         attribute, info, inline, config)
          if expanded
            specs.concat(expanded)
            representation = nil
          else
            representation = default_representation(info)
          end
        end
        if representation
          spec = configured_accessor_spec(
            doc, schema, prefix, attribute, entity_ids, inline, config,
            forced_content: forced_content,
            forced_representation: representation,
            tag_source: entry[:tag_source]
          )
          specs << spec if spec
        end
        return nil if specs.empty?

        {
          attribute: attribute,
          owning_entity: entity,
          specs: specs,
          redeclared: false,
        }
      end

      # rubocop:disable-next Metrics/ParameterLists
      def substitute_redeclared_groups(levels, doc, schema, prefix, entity,
                                       data, redeclared_entries, inline, config)
        copied = levels.map do |level|
          { entity: level[:entity], groups: level[:groups].dup }
        end
        replaced = []
        orphans = []
        redeclared_entries.each do |entry|
          original_id = entry[:redeclaration][:original_id]
          group = inheritance_attribute_group(
            doc, schema, prefix, entity, data[:entity_ids], entry, inline,
            config
          )
          next unless group

          group[:redeclared] = true
          slot = find_group_slot(copied, original_id)
          if slot
            level_index, group_index = slot
            copied[level_index][:groups][group_index] = group
            replaced << group
          else
            orphans << entry
          end
        end
        [copied, replaced, orphans]
      end

      def find_group_slot(levels, attribute_id)
        key = attribute_id&.safe_downcase
        return nil unless key

        levels.each_with_index do |level, level_index|
          group_index = level[:groups].find_index do |group|
            group[:attribute] &&
              group[:attribute].id&.safe_downcase == key
          end
          return [level_index, group_index] if group_index
        end
        nil
      end

      def remove_renamed_groups(levels, renamed_entries)
        original_ids = renamed_entries.filter_map do |entry|
          entry[:redeclaration][:original_id]&.safe_downcase
        end
        return levels if original_ids.empty?

        levels.map do |level|
          groups = level[:groups].reject do |group|
            group[:attribute] &&
              original_ids.include?(group[:attribute].id&.safe_downcase)
          end
          { entity: level[:entity], groups: groups }
        end
      end

      def restriction_type_body(doc, levels, base_ref)
        content = doc.create_element("xs:complexContent")
        restriction = doc.create_element("xs:restriction")
        restriction.set_attributes("base" => base_ref)
        model = effective_model_node(doc, levels, levels.length - 1)
        restriction.add_child(model) if model
        redeclared_attribute_specs(levels).each do |spec|
          restriction.add_child(spec[:node])
        end
        content.add_child(restriction)
        content
      end

      def redeclared_attribute_specs(levels)
        levels.flat_map do |level|
          level[:groups].select { |group| group[:redeclared] }.flat_map do |group|
            group[:specs].select { |spec| spec[:mode] == :attribute }
          end
        end
      end

      # The supertype's effective content particle structure: one
      # sequence per extension level, nested as XML Schema extension
      # nests them (8.5.4.3/8.5.4.4 NOTE).
      def effective_model_node(doc, levels, index)
        return nil if index.negative?

        own = level_particle(doc, levels[index])
        return own if index.zero?

        previous = effective_model_node(doc, levels, index - 1)
        return own if previous.nil?
        return previous if own.nil?

        sequence = doc.create_element("xs:sequence")
        sequence.add_child(previous)
        sequence.add_child(own)
        sequence
      end

      def level_particle(doc, level)
        specs = level[:groups].flat_map { |group| group[:specs] }
        elements = specs.select do |spec|
          ELEMENT_SPEC_MODES.include?(spec[:mode])
        end
        return nil if elements.empty? && !specs.empty?

        sequence = doc.create_element("xs:sequence")
        elements.each { |spec| sequence.add_child(spec[:node]) }
        sequence
      end

      # 10.5.1/8.6: accessor specs for an entity's attributes, expanding
      # no-tag attributes into the associated entity's accessors.
      def configured_entity_specs(doc, schema, prefix, entity, entity_ids,
                                  attribute_list, inline, config)
        tag_source = config.tag_source_for(entity.id)
        specs = []
        attribute_list.each do |attribute|
          declaring = declaring_entity_for(entity, attribute)
          declaring_id = declaring ? declaring.id : entity.id
          next unless config.attribute_kept?(
            attribute_id: attribute.id, entity_ids: entity_ids,
          )
          next unless config.inverted_attribute_kept?(declaring_id,
                                                      attribute.id)

          info = TypeInfo.resolve(schema, attribute.type)
          forced_content = if config.inversion_for(declaring_id, attribute.id)
                             "ref"
                           end
          exp_attribute = config.exp_attribute_for(
            type_kind: info.entity? ? :entity : :other,
            entity_ids: entity_ids, attribute_id: attribute.id
          )
          representation = applied_representation(exp_attribute, info, config)
          if representation == "no-tag"
            expanded = expand_no_tag_specs(doc, schema, prefix, entity,
                                           attribute, info, inline, config)
            if expanded
              specs.concat(expanded)
              next
            end
            representation = default_representation(info)
          end
          spec = configured_accessor_spec(
            doc, schema, prefix, attribute, entity_ids, inline, config,
            forced_content: forced_content,
            forced_representation: representation,
            tag_source: tag_source && tag_source.casecmp?(attribute.id.to_s)
          )
          specs << spec if spec
        end
        specs
      end

      # 10.5.1.5/8.6.6: no-tag replaces the accessor by the accessors of
      # the associated entity data type. A polymorphic value is an
      # error (10.2.5); OPTIONAL falls back to the default double-tag.
      def expand_no_tag_specs(doc, schema, prefix, _entity, attribute, info,
                              inline, config)
        associated = info.entity
        return nil unless associated

        if entity_has_subtypes?(schema, associated)
          raise Expressir::UsageError,
                "exp-attribute=\"no-tag\" on attribute '#{attribute.id}' " \
                "requires an entity data type without subtypes (10.2.5)"
        end
        return nil if attribute.respond_to?(:optional) && attribute.optional

        associated_ids = [associated.id] +
          Array(associated.supertype_closure).map(&:id)
        closure_attributes(associated).filter_map do |assoc_attribute|
          next unless config.attribute_kept?(
            attribute_id: assoc_attribute.id, entity_ids: associated_ids,
          )
          next unless config.inverted_attribute_kept?(associated.id,
                                                      assoc_attribute.id)

          assoc_info = TypeInfo.resolve(schema, assoc_attribute.type)
          exp_attribute = config.exp_attribute_for(
            type_kind: assoc_info.entity? ? :entity : :other,
            entity_ids: associated_ids, attribute_id: assoc_attribute.id
          )
          representation = applied_representation(exp_attribute, assoc_info,
                                                  config)
          configured_accessor_spec(
            doc, schema, prefix, assoc_attribute, associated_ids, inline,
            config, forced_representation: representation,
                    tag_source: config.tag_source_for(associated.id)&.casecmp?(
                      assoc_attribute.id.to_s,
                    )
          )
        end
      end

      def entity_has_subtypes?(schema, entity)
        Array(schema.entities).any? do |candidate|
          candidate.id != entity.id &&
            Array(candidate.supertype_closure).any? do |supertype|
              supertype.id == entity.id
            end
        end
      end

      def validate_configured_spec_names!(specs, entity)
        seen = {}
        specs.each do |spec|
          name = spec[:name]
          if name.nil? && spec[:node]
            name = spec[:node].attribute("name")&.value
          end
          next unless name && !name.empty?

          key = name.downcase
          if seen.key?(key)
            raise Expressir::UsageError,
                  "configured accessors for entity '#{entity.id}' " \
                  "conflict on '#{name}' (10.2.5)"
          end
          seen[key] = spec
        end
      end

      def declaring_entity_for(entity, attribute)
        ([entity] + Array(entity.supertype_closure)).find do |candidate|
          Array(candidate.attributes).any? { |attr| attr.equal?(attribute) } ||
            Array(candidate.attributes).any? do |attr|
              attr.instance_of?(Model::Declarations::Attribute) &&
                attr.id&.safe_downcase == attribute.id&.safe_downcase
            end
        end
      end

      def direct_explicit_attributes(entity)
        Array(entity.attributes).select do |attribute|
          attribute.instance_of?(Model::Declarations::Attribute) &&
            !derived_or_inverse?(attribute)
        end
      end

      def derived_or_inverse?(attribute)
        attribute.respond_to?(:kind) &&
          [Model::Declarations::Attribute::DERIVED,
           Model::Declarations::Attribute::INVERSE].include?(attribute.kind)
      end

      def entity_base_type_ref(entity, config, prefix, inline)
        root_name = active_configuration(config)&.root_entity_name
        if root_name && immediate_supertype_ids(entity).empty?
          "#{prefix}:#{root_name}"
        else
          generic_entity_type_ref(inline, prefix, config)
        end
      end

      # 10.2.15/8.5.4: the XML type of the inheritance-mapped
      # supertype; nil for a root entity or a connection point. The
      # supertype element is also the substitution-group head and the
      # restriction/extension base.
      def inheritance_mapping_base(schema, entity, config, prefix)
        chain = inheritance_mapping_chain(schema, entity, config)
        return nil if chain.length < 2

        "#{prefix}:#{mapped(chain[-2].id, config, :entity)}"
      end

      def configured_complex_content_body(doc, prefix, node, specs, inline,
                                          base: nil, sequence: false)
        content = doc.create_element("xs:complexContent")
        extension = doc.create_element("xs:extension")
        extension.set_attributes(
          "base" => base || exp_name("Entity", inline, prefix),
        )
        elements = specs.select do |spec|
          ELEMENT_SPEC_MODES.include?(spec[:mode])
        end
        attributes = specs.select { |spec| spec[:mode] == :attribute }
        if !elements.empty? || specs.empty?
          group = doc.create_element(sequence ? "xs:sequence" : "xs:all")
          elements.each { |spec| group.add_child(spec[:node]) }
          extension.add_child(group)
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
        :optional, :use, :entity_ids, :attribute_id, :content,
        keyword_init: true
      )

      # rubocop:disable-next Metrics/ParameterLists
      def configured_accessor_spec(doc, schema, prefix, attribute, entity_ids,
                                   inline, config, forced_content: nil,
                                   forced_representation: nil,
                                   tag_source: false)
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
        content = if info.entity?
                    effective_content(content, use_id, exp_type)
                  else
                    effective_content_for_non_entity(content, use_id, exp_type)
                  end
        content = forced_content if forced_content
        notation = config.notation_for(
          type_ids: info.type_ids, entity_ids: entity_ids,
          attribute_id: attribute.id
        )
        optional = attribute.respond_to?(:optional) && attribute.optional
        optional = true if tag_source
        context = AccessorContext.new(
          doc: doc, schema: schema, prefix: prefix, inline: inline,
          config: config, info: info,
          name: mapped(attribute.id, config, :attribute, entity_ids: entity_ids,
                                                         attribute_id: attribute.id),
          map_type: configured_attribute_map(config, info, entity_ids,
                                             attribute.id),
          optional: optional,
          use: config.use_for(entity_ids: entity_ids,
                              attribute_id: attribute.id),
          entity_ids: entity_ids, attribute_id: attribute.id,
          content: content
        )
        representation = forced_representation ||
          applied_representation(exp_attribute, info, config)

        ref = config.ref_for_attribute(
          attribute_id: attribute.id, entity_ids: entity_ids,
        )
        return configured_ref_spec(context, ref, representation) if ref

        implementation = config.implementation_for_attribute(
          attribute_id: attribute.id, entity_ids: entity_ids,
        )
        if implementation
          return configured_implementation_spec(context, implementation,
                                                representation)
        end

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
              context.schema, info, inline, config, attr_map: context.map_type,
                                                    prefix: context.prefix
            ),
            attribute: attribute,
          }
        else
          configured_attribute_tag_spec(context, notation: notation,
                                                 content: content)
        end
      end

      # 10.5.1 exp-attribute applicability (the shared Configuration
      # rule).
      def applied_representation(exp_attribute, info, config = nil)
        if config
          return config.applied_exp_attribute(
            exp_attribute,
            entity: info.entity?, simple: info.simple?,
            named: config.named_type?(info)
          )
        end

        case exp_attribute
        when "no-tag"
          info.entity? ? "double-tag" : "attribute-tag"
        when "type-tag"
          info.entity? ? "type-tag" : "attribute-tag"
        when "no-tag-simple"
          info.simple? ? "no-tag-simple" : "attribute-tag"
        when "double-tag"
          "double-tag"
        else
          exp_attribute
        end
      end

      def default_representation(info)
        info.entity? ? "double-tag" : "attribute-tag"
      end

      def effective_content(content, use_id, exp_type)
        return "value" if use_id
        return "value" if content == "value"
        return "ref" if content == "ref"
        return "value" if exp_type == "value"

        "ref"
      end

      # 9.4.1 for non-entity values: by-value unless content=ref or
      # exp-type=root.
      def effective_content_for_non_entity(content, use_id, exp_type)
        return "value" if use_id
        return "value" if content == "value"
        return "ref" if content == "ref"
        return "value" if exp_type == "value"
        return "ref" if exp_type == "root"

        "value"
      end

      # 10.2.19: ref replaces the accessor mapping with a reference.
      def configured_ref_spec(context, ref, representation)
        if representation == "attribute-content"
          node = context.doc.create_element("xs:attribute")
          node.set_attributes(
            "ref" => ref,
            "use" => context.optional ? "optional" : "required",
          )
          { mode: :attribute, node: node }
        else
          node = context.doc.create_element("xs:element")
          node.set_attributes(
            "ref" => ref,
            "minOccurs" => context.optional ? "0" : "1",
          )
          { mode: :ref, node: node }
        end
      end

      # 10.2.21: implementation inserts the XML Schema type
      # specification verbatim as the accessor's data type.
      def configured_implementation_spec(context, implementation,
                                         representation)
        if representation == "attribute-content"
          node = context.doc.create_element("xs:attribute")
          node.set_attributes("name" => context.name)
          node.set_attributes(
            "use" => accessor_use(context.use, context.optional),
          )
          append_xml_fragment(
            context.doc, node, implementation,
            namespaces: fragment_namespaces(context.config, context.schema,
                                            context.prefix)
          )
          { mode: :attribute, node: node }
        else
          node = context.doc.create_element("xs:element")
          node.set_attributes("name" => context.name)
          apply_element_occurrence!(node, context.optional, context.use)
          append_xml_fragment(
            context.doc, node, implementation,
            namespaces: fragment_namespaces(context.config, context.schema,
                                            context.prefix)
          )
          { mode: :element, node: node }
        end
      end

      # 10.3.5/8.6.2: INVERSE attributes kept by an inverse directive
      # or keep-all, and new explicit attributes created by invert.
      def configured_inverse_specs(doc, schema, prefix, entity, inline, config)
        specs = []
        entity_ids = [entity.id] +
          Array(entity.supertype_closure).map(&:id)
        inverse_attributes(entity).each do |inverse_attribute|
          declaring = declaring_entity_for(entity, inverse_attribute)
          declaring_id = declaring ? declaring.id : entity.id
          next unless config.inverse_attribute_kept?(declaring_id,
                                                     inverse_attribute.id)

          spec = configured_inverse_attribute_spec(
            doc, schema, prefix, inverse_attribute, entity_ids, inline, config
          )
          specs << spec if spec
        end
        config.invert_directives_for(entity.id).each do |entry|
          inverse = entry[:inverse]
          spec = configured_inverted_attribute_spec(
            doc, schema, prefix, entity, inverse, entity_ids, inline, config
          )
          specs << spec if spec
        end
        specs
      end

      def inverse_attributes(entity)
        ([entity] + Array(entity.supertype_closure)).flat_map do |decl|
          Array(decl.attributes).select do |attribute|
            attribute.is_a?(Model::Declarations::InverseAttribute) ||
              (attribute.respond_to?(:kind) &&
               attribute.kind == Model::Declarations::Attribute::INVERSE)
          end
        end.uniq { |attribute| attribute.id&.safe_downcase }
      end

      def configured_inverse_attribute_spec(doc, schema, prefix,
                                            inverse_attribute, entity_ids,
                                            inline, config)
        directive = config.inverse_directive_for(
          entity_ids.first, inverse_attribute.id
        )
        info = TypeInfo.resolve(schema, inverse_attribute.type)
        attribute = synthetic_inverse_attribute(inverse_attribute, directive)
        exp_attribute = directive&.exp_attribute ||
          (if inverse_attribute.type.respond_to?(:entity?) &&
           inverse_attribute.type.entity?
             "double-tag"
           end)
        representation = exp_attribute && applied_representation(
          exp_attribute, info, config
        )
        if directive&.ref
          context = AccessorContext.new(
            doc: doc, schema: schema, prefix: prefix, inline: inline,
            config: config, info: info,
            name: mapped(attribute.id, config, :attribute,
                         entity_ids: entity_ids, attribute_id: attribute.id),
            map_type: nil, optional: attribute.optional, use: nil,
            entity_ids: entity_ids, attribute_id: attribute.id,
            content: directive.content
          )
          return configured_ref_spec(
            context, directive.ref,
            representation || default_representation(info)
          )
        end
        configured_accessor_spec(
          doc, schema, prefix, attribute, entity_ids, inline, config,
          forced_representation: representation
        )
      end

      def synthetic_inverse_attribute(inverse_attribute, directive)
        Model::Declarations::Attribute.new(
          id: directive&.name || inverse_attribute.id,
          kind: Model::Declarations::Attribute::EXPLICIT,
          optional: inverse_attribute.optional != false,
          type: inverse_attribute.type,
        )
      end

      # 10.3.5: invert creates a new explicit attribute on the
      # associated entity whose data type is the owning entity (or a
      # SET with the minOccurs/maxOccurs bounds).
      def configured_inverted_attribute_spec(doc, schema, prefix, _entity,
                                             inverse, entity_ids, inline,
                                             config)
        owner_id, attribute_id = inverse.invert.to_s.split(".", 2)
        owner = TypeInfo.find_entity(schema, owner_id)
        unless owner && attribute_id
          raise Expressir::UsageError,
                "inverse invert='#{inverse.invert}' does not name an " \
                "owning entity attribute (10.3.5)"
        end
        type = Model::References::SimpleReference.new(id: owner.id)
        optional = inverse.min_occurs.to_i.zero?
        if inverse.max_occurs != 1
          type = Model::DataTypes::Set.new(base_type: type)
        end
        attribute = Model::Declarations::Attribute.new(
          id: inverse.name,
          kind: Model::Declarations::Attribute::EXPLICIT,
          optional: optional,
          type: type,
        )
        info = TypeInfo.resolve(schema, type)
        exp_attribute = inverse.exp_attribute || "double-tag"
        spec = if inverse.ref
                 context = AccessorContext.new(
                   doc: doc, schema: schema, prefix: prefix, inline: inline,
                   config: config, info: info,
                   name: mapped(inverse.name, config, :attribute,
                                entity_ids: entity_ids,
                                attribute_id: inverse.name),
                   map_type: nil, optional: optional, use: nil,
                   entity_ids: entity_ids, attribute_id: inverse.name,
                   content: inverse.content
                 )
                 configured_ref_spec(
                   context, inverse.ref,
                   applied_representation(exp_attribute, info, config)
                 )
               else
                 configured_accessor_spec(
                   doc, schema, prefix, attribute, entity_ids, inline, config,
                   forced_representation: applied_representation(
                     exp_attribute, info, config
                   ),
                   forced_content: inverse.content
                 )
               end
        apply_inverse_occurrence!(spec, inverse)
        spec
      end

      def apply_inverse_occurrence!(spec, inverse)
        node = spec[:node]
        return unless node
        return if spec[:mode] == :attribute

        node.set_attributes("minOccurs" => inverse.min_occurs.to_s) if
          inverse.min_occurs
        if inverse.max_occurs == "unbounded"
          node.set_attributes("maxOccurs" => "unbounded")
        elsif inverse.max_occurs && inverse.max_occurs != 1
          node.set_attributes("maxOccurs" => inverse.max_occurs.to_s)
        end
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
        if context.info.entity? ||
            (context.content == "ref" && !context.info.aggregate?) ||
            (context.content == "ref" && context.info.aggregate?)
          node.set_attributes("type" => "xs:IDREF")
        elsif context.info.aggregate?
          configured_attribute_content_aggregate(context, node)
        else
          node.set_attributes(
            "type" => configured_simple_type_name(
              context.schema, context.info, context.inline, context.config,
              attr_map: context.map_type, prefix: context.prefix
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
            context.schema, info.base, context.inline, context.config,
            prefix: context.prefix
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
        instance_element_ref(
          context.schema, context.info, context.prefix, context.inline,
          context.config
        )
      end

      # 8.6.5/9.4.5: type-tag for entity and named non-entity data
      # types (defined simple/enumeration types and aggregates of named
      # types).
      def configured_type_tag_spec(context)
        info = context.info
        node = context.doc.create_element("xs:element")
        if info.entity?
          entity_name = mapped(info.entity.id, context.config, :entity)
          node.set_attributes("ref" => "#{context.prefix}:#{entity_name}")
          apply_element_occurrence!(node, context.optional, context.use)
          return { mode: :ref, node: node }
        end
        if info.aggregate?
          base = info.base
          ref = if base.entity?
                  "#{context.prefix}:#{mapped(base.entity.id, context.config, :entity)}"
                else
                  name = TypeInfo.instance_element_name(
                    base, context.config,
                    map: if base.simple?
                           context.config.map_for(type_ids: base.type_ids)
                         end
                  )
                  "#{context.prefix}:#{name}"
                end
          node.set_attributes(
            "ref" => ref, "minOccurs" => "0",
            "maxOccurs" => "unbounded"
          )
          return { mode: :ref, node: node }
        end

        name = TypeInfo.instance_element_name(info, context.config,
                                              map: context.map_type)
        node.set_attributes("ref" => "#{context.prefix}:#{name}")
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
                                       context.prefix, context.config))
        end
      end

      def configured_simple_attribute_tag_content(context, node, notation)
        info = context.info
        type_name = configured_simple_type_name(
          context.schema, info, context.inline, context.config,
          attr_map: context.map_type, prefix: context.prefix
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
        if base.aggregate?
          node.add_child(
            configured_nested_aggregate_type_node(
              context.doc, context.schema, context.prefix, nil, info,
              context.inline, context.config,
              entity_ids: context.entity_ids,
              attribute_id: context.attribute_id
            ),
          )
          return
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
            context.schema, base, context.inline, context.config,
            prefix: context.prefix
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
                                      attr_map: nil, prefix: nil)
        if info.defined_type
          if attr_map
            config.validate_map!(attr_map, info.map_fundamental)
            return mapped_type_name(attr_map, prefix)
          end
          name = mapped(info.defined_type.id, config, :type)
          return prefix ? "#{prefix}:#{name}" : name
        end

        map = attr_map ||
          (info.simple? ? config.map_for(type_ids: info.type_ids) : nil)
        config.validate_map!(map, info.map_fundamental) if
          map && info.map_fundamental

        case info.kind
        when :boolean then "xs:boolean"
        when :logical then exp_name("logical", inline, prefix || "exp")
        when :binary
          if map == "xs:base64Binary"
            exp_name("base64Binary", inline, prefix || "exp")
          else
            exp_name("hexBinary", inline, prefix || "exp")
          end
        when :integer
          map ? mapped_type_name(map, prefix) : "xs:integer"
        when :real, :number
          map ? mapped_type_name(map, prefix) : "xs:double"
        when :string, :aggregate
          map ? mapped_type_name(map, prefix) : "xs:string"
        when :enumeration
          raise Expressir::Error,
                "anonymous enumeration type needs a defined TYPE wrapper"
        else
          raise Expressir::Error,
                "type outside the v1 configured derivation"
        end
      end

      # 7.6.5/8.5.5: the global instance element, in the generic/root/
      # supertype substitution group.
      def entity_element_node(doc, schema, prefix, entity, inline, config = nil,
                              type_name: nil)
        active = active_configuration(config)
        name = mapped(entity.id, config, :entity)
        node = doc.create_element("xs:element")
        substitution = if active
                         entity_substitution_group(schema, entity, config,
                                                   prefix, inline)
                       else
                         exp_name("Entity", inline, prefix)
                       end
        node.set_attributes(
          "name" => name,
          "type" => "#{prefix}:#{type_name || name}",
          "substitutionGroup" => substitution,
        )
        if active
          node.set_attributes("nillable" => "true")
          if inheritance_applies?(entity, config)
            node.set_attributes("block" => "extension restriction")
          end
        end
        node
      end

      def entity_substitution_group(schema, entity, config, prefix, inline)
        base = inheritance_mapping_base(schema, entity, config, prefix)
        return base if base

        ids = immediate_supertype_ids(entity)
        root_name = active_configuration(config)&.root_entity_name
        if ids.empty? && root_name
          return "#{prefix}:#{root_name}"
        end

        generic_entity_element_ref(inline, prefix, config)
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
          node.add_child(ref_form_node(doc, inline, prefix, config))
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
        component.add_child(ref_form_node(doc, inline, prefix, config))
        sequence.add_child(component)
        content.add_child(sequence)
        content
      end

      # The concrete ref form: an anonymous empty extension of
      # exp:Entity — content-free, carrying the base's ref/href
      # attributes. Entity-valued positions in a P21 instance hold
      # references (#N ids), never inline content (#565).
      def ref_form_node(doc, inline, prefix, config = nil)
        content = doc.create_element("xs:complexContent")
        extension = doc.create_element("xs:extension")
        extension.set_attributes(
          "base" => generic_entity_type_ref(inline, prefix, config),
        )
        content.add_child(extension)
        content
      end

      # 7.8/8.8: the context-schema specific uos element — in the
      # exp:uos substitution group, extending the exp:uos carrier,
      # with a repeating choice over the exp:Entity substitution
      # head (every entity instance element) and the complexEntity
      # carrier. 10.3.8: the configured name renames it.
      def uos_node(doc, schema, prefix, inline, config = nil)
        active = active_configuration(config)
        uos_name = active ? active.uos_element_name : "uos"
        # inline mode names the carrier uos_base (the derived type
        # is uos); the imported base schema names it exp:uos;
        # containerObject renames the carrier (10.3.7.3).
        carrier_element = carrier_ref(inline, prefix, config)
        carrier_type = carrier_type_ref(inline, prefix, config, schema: schema)
        element_substitution = if active&.container_object
                                 carrier_element
                               else
                                 (inline ? "#{prefix}:uos_base" : "exp:uos")
                               end
        element = doc.create_element("xs:element")
        element.set_attributes(
          "name" => uos_name,
          "type" => "#{prefix}:#{uos_name}",
          "substitutionGroup" => element_substitution,
        )
        if active&.generate_keys?
          generate_key_nodes(doc, schema, prefix, active).each do |key_node|
            element.add_child(key_node)
          end
        end
        node = doc.create_element("xs:complexType")
        node.set_attributes("name" => uos_name)
        complex_content = doc.create_element("xs:complexContent")
        extension = doc.create_element("xs:extension")
        extension.set_attributes("base" => carrier_type)
        choice = doc.create_element("xs:choice")
        choice.set_attributes("minOccurs" => "0", "maxOccurs" => "unbounded")
        head = doc.create_element("xs:element")
        head.set_attributes(
          "ref" => generic_entity_element_ref(inline, prefix, config),
        )
        choice.add_child(head)
        complex = doc.create_element("xs:element")
        complex.set_attributes("ref" => exp_name("complexEntity", inline, prefix))
        choice.add_child(complex)
        extension.add_child(choice)
        complex_content.add_child(extension)
        node.add_child(complex_content)
        [element, node]
      end

      # 8.4.6/8.5.9/8.6.3.1/8.6.4.4: generate-keys="true" identity
      # constraints: xs:key definitions for entity and defined-type
      # instance elements plus xs:keyref definitions for by-reference
      # accessors.
      def generate_key_nodes(doc, schema, prefix, config)
        schema_id = mapped(schema.id, config, :schema)
        entities = Array(schema.entities).select do |entity|
          config.entity_kept?(entity.id)
        end
        names = entities.to_h do |entity|
          [entity.id, mapped(entity.id, config, :entity)]
        end
        subtypes = entity_subtype_names(entities, names)
        all_keys, subtypes_keys, keyrefs, non_entity_keyrefs =
          attribute_key_references(schema, entities, subtypes, config)
        nodes = entity_key_nodes(
          doc, entities, names, subtypes, all_keys, subtypes_keys,
          schema_id, prefix
        )
        nodes.concat(
          accessor_keyref_nodes(doc, keyrefs, names, config, schema_id, prefix),
        )
        nodes.concat(
          non_entity_keyref_nodes(
            doc, non_entity_keyrefs, names, config, schema_id, prefix
          ),
        )
        nodes.concat(
          defined_type_key_nodes(doc, schema, config, schema_id, prefix),
        )
        nodes
      end

      def entity_subtype_names(entities, names)
        subtypes = Hash.new { |hash, key| hash[key] = [] }
        entities.each do |entity|
          Array(entity.supertype_closure).each do |supertype|
            subtypes[supertype.id] << names[entity.id]
          end
        end
        subtypes
      end

      def attribute_key_references(schema, entities, subtypes, config)
        all_keys = {}
        subtypes_keys = {}
        keyrefs = []
        non_entity_keyrefs = []
        entities.each do |entity|
          entity_ids = [entity.id] +
            Array(entity.supertype_closure).map(&:id)
          closure_attributes(entity).each do |attribute|
            next unless config.attribute_kept?(
              attribute_id: attribute.id, entity_ids: entity_ids,
            )

            usage = attribute_key_usage(schema, config, entity_ids, attribute,
                                        subtypes)
            next unless usage

            case usage.first
            when :all_key
              all_keys[usage[1].id] = true
              keyrefs << [:attribute, entity, attribute, usage[1], :allKey]
            when :subtype_key
              subtypes_keys[usage[1].id] = true
              keyrefs << [:element, entity, attribute, usage[1], :subtypesKey]
            when :key
              keyrefs << [:element, entity, attribute, usage[1], :key]
            when :non_entity_attribute
              non_entity_keyrefs << [:attribute, entity, attribute, usage[1]]
            when :non_entity_element
              non_entity_keyrefs << [:element, entity, attribute, usage[1]]
            end
          end
        end
        [all_keys, subtypes_keys, keyrefs, non_entity_keyrefs]
      end

      def attribute_key_usage(schema, config, entity_ids, attribute, subtypes)
        info = TypeInfo.resolve(schema, attribute.type)
        exp_attribute = config.exp_attribute_for(
          type_kind: info.entity? ? :entity : :other,
          entity_ids: entity_ids, attribute_id: attribute.id
        )
        representation = applied_representation(exp_attribute, info, config)
        content = config.content_for(entity_ids: entity_ids,
                                     attribute_id: attribute.id)
        return entity_key_usage(representation, content, info, subtypes) if
          info.entity?

        instance_name = non_entity_instance_name(info, config)
        return nil unless instance_name

        tagless = info.aggregate? && configured_aggregate_tagless(
          schema, config, info, entity_ids: entity_ids,
                                attribute_id: attribute.id,
                                default: default_tagless?(info, config)
        )
        if representation == "attribute-content" &&
            (content == "ref" || (info.aggregate? && !tagless))
          return [:non_entity_attribute, instance_name]
        end
        return [:non_entity_element, instance_name] if
          representation == "attribute-tag" && content == "ref"

        nil
      end

      def entity_key_usage(representation, content, info, subtypes)
        if representation == "attribute-content"
          return [:all_key, info.entity]
        end
        return nil unless representation == "attribute-tag" &&
          content != "value"

        if subtypes[info.entity.id].any?
          [:subtype_key, info.entity]
        else
          [:key, info.entity]
        end
      end

      def entity_key_nodes(doc, entities, names, subtypes, all_keys,
                           subtypes_keys, schema_id, prefix)
        nodes = []
        entities.each do |entity|
          name = names[entity.id]
          unless entity.abstract
            nodes << key_node(doc, "#{schema_id}___#{name}-key",
                              "#{prefix}:#{name}")
          end
          if all_keys[entity.id]
            selectors = []
            selectors << "#{prefix}:#{name}" unless entity.abstract
            subtypes[entity.id].sort.each do |subtype|
              selectors << "#{prefix}:#{subtype}"
            end
            unless selectors.empty?
              nodes << key_node(doc, "#{schema_id}___#{name}-allKey",
                                selectors.join(" | "))
            end
          end
          if subtypes_keys[entity.id]
            selectors = subtypes[entity.id].sort.map do |subtype|
              "#{prefix}:#{subtype}"
            end
            unless selectors.empty?
              nodes << key_node(doc, "#{schema_id}___#{name}-subtypesKey",
                                selectors.join(" | "))
            end
          end
          next if entity.abstract

          nodes << keyref_node(
            doc,
            "#{schema_id}___#{name}-keyref",
            "#{prefix}:#{schema_id}___#{name}-key",
            ".//#{prefix}:#{name}", "@ref"
          )
        end
        nodes
      end

      def mapped_attribute_name(entity, attribute, config)
        entity_ids = [entity.id] +
          Array(entity.supertype_closure).map(&:id)
        mapped(attribute.id, config, :attribute, entity_ids: entity_ids,
                                                 attribute_id: attribute.id)
      end

      def accessor_keyref_nodes(doc, keyrefs, names, config, schema_id, prefix)
        keyrefs.map do |kind, entity, attribute, assoc, suffix|
          entity_name = names[entity.id]
          assoc_name = names[assoc.id]
          attribute_name = mapped_attribute_name(entity, attribute, config)
          selector, field = if kind == :attribute
                              [".//#{prefix}:#{entity_name}",
                               "@#{attribute_name}"]
                            else
                              [".//#{prefix}:#{entity_name}/#{attribute_name}",
                               "@ref"]
                            end
          keyref_node(
            doc,
            "#{schema_id}___#{entity_name}___#{attribute_name}-keyref",
            "#{prefix}:#{schema_id}___#{assoc_name}-#{suffix}",
            selector, field
          )
        end
      end

      def non_entity_keyref_nodes(doc, keyrefs, names, config, schema_id, prefix)
        keyrefs.map do |kind, entity, attribute, instance_name|
          entity_name = names[entity.id]
          attribute_name = mapped_attribute_name(entity, attribute, config)
          selector, field = if kind == :attribute
                              [".//#{prefix}:#{entity_name}",
                               "@#{attribute_name}"]
                            else
                              [".//#{prefix}:#{entity_name}/#{attribute_name}",
                               "@ref"]
                            end
          keyref_node(
            doc,
            "#{schema_id}___#{entity_name}___#{attribute_name}-keyref",
            "#{prefix}:#{schema_id}___#{instance_name}-key",
            selector, field
          )
        end
      end

      def defined_type_key_nodes(doc, schema, config, schema_id, prefix)
        nodes = []
        Array(schema.types).each do |type|
          next unless config.type_kept?(type.id)

          info = TypeInfo.resolve(schema, type.underlying_type,
                                  type_ids: [type.id]).dup
          info.defined_type = type
          next unless info.simple? || info.enumeration? || info.aggregate?

          instance_name = defined_type_instance_name(info, config)
          next unless instance_name

          nodes << key_node(doc, "#{schema_id}___#{instance_name}-key",
                            "#{prefix}:#{instance_name}")
          nodes << keyref_node(
            doc, "#{schema_id}___#{instance_name}-keyref",
            "#{prefix}:#{schema_id}___#{instance_name}-key",
            ".//#{prefix}:#{instance_name}", "@ref"
          )
        end
        collect_anonymous_aggregates(schema, config).each do |info|
          instance_name = TypeInfo.aggregate_instance_element_name(info,
                                                                   config)
          nodes << key_node(doc, "#{schema_id}___#{instance_name}-key",
                            "#{prefix}:#{instance_name}")
          nodes << keyref_node(
            doc, "#{schema_id}___#{instance_name}-keyref",
            "#{prefix}:#{schema_id}___#{instance_name}-key",
            ".//#{prefix}:#{instance_name}", "@ref"
          )
        end
        nodes
      end

      def defined_type_instance_name(info, config)
        TypeInfo.instance_element_name(
          info, config,
          map: info.simple? ? config.map_for(type_ids: info.type_ids) : nil
        )
      end

      def non_entity_instance_name(info, config)
        if info.aggregate?
          map = if info.base&.simple?
                  config.map_for(type_ids: info.base.type_ids)
                end
          TypeInfo.instance_element_name(info, config, map: map)
        elsif info.defined_type || info.enumeration?
          map = info.simple? ? config.map_for(type_ids: info.type_ids) : nil
          TypeInfo.instance_element_name(info, config, map: map)
        end
      end

      def key_node(doc, name, selector_xpath)
        key = doc.create_element("xs:key")
        key.set_attributes("name" => name)
        selector = doc.create_element("xs:selector")
        selector.set_attributes("xpath" => selector_xpath)
        field = doc.create_element("xs:field")
        field.set_attributes("xpath" => "@id")
        key.add_child(selector)
        key.add_child(field)
        key
      end

      def keyref_node(doc, name, refer, selector_xpath, field_xpath)
        keyref = doc.create_element("xs:keyref")
        keyref.set_attributes("name" => name, "refer" => refer)
        selector = doc.create_element("xs:selector")
        selector.set_attributes("xpath" => selector_xpath)
        field = doc.create_element("xs:field")
        field.set_attributes("xpath" => field_xpath)
        keyref.add_child(selector)
        keyref.add_child(field)
        keyref
      end

      # Explicit attributes of the supertype closure plus the entity's
      # own, in clause 7 slot order; a redeclaration occupies the
      # inherited slot (8.5.4.1/8.6.2.4).
      def closure_attributes(entity)
        entries = []
        index = {}
        (entity.supertype_closure.to_a + [entity]).each do |decl|
          Array(decl.attributes).each do |attr|
            next unless attr.instance_of?(Model::Declarations::Attribute)

            key = attr.id&.safe_downcase
            original = redeclaration_original_id(attr)
            if original && index.key?(original)
              position = index.delete(original)
              index[key] = position if key
              entries[position] = attr
            elsif key && index.key?(key)
              entries[index[key]] = attr
            else
              index[key] = entries.length if key
              entries << attr
            end
          end
        end
        entries
      end

      # The original attribute identifier named by a redeclaration
      # (SELF\ENTITY.attr / RENAMED); nil for a plain declaration.
      def redeclaration_original_id(attribute)
        reference = attribute.respond_to?(:supertype_attribute) &&
          attribute.supertype_attribute
        return nil unless reference

        if reference.respond_to?(:attribute)
          nested = reference.attribute
          return nested.id if nested.respond_to?(:id)
        end

        reference.respond_to?(:id) ? reference.id : nil
      end

      # 8.5.4/8.6.2.4: a redeclared attribute (SELF\ENTITY.attr or a
      # same-named attribute in the entity declaration) and whether the
      # redeclaration renames the supertype attribute.
      def redeclaration_info(entity, attribute)
        original_id = redeclaration_original_id(attribute)
        original_attribute = if original_id
                               find_inherited_attribute(entity, original_id,
                                                        attribute)
                             else
                               find_inherited_attribute(entity, attribute.id,
                                                        nil)
                             end
        return nil unless original_attribute

        {
          original_id: original_attribute.id,
          original_attribute: original_attribute,
          renamed: !!(attribute.id &&
            !attribute.id.casecmp?(original_attribute.id.to_s)),
        }
      end

      def find_inherited_attribute(entity, attribute_id, redeclaration)
        return nil unless attribute_id

        key = attribute_id.safe_downcase
        supertypes = Array(entity.supertype_closure)
        qualified = if redeclaration
                      redeclaration_supertype_id(redeclaration)
                    end
        ordered = if qualified
                    named = supertypes.find do |supertype|
                      supertype.id&.safe_downcase == qualified.safe_downcase
                    end
                    if named
                      [named] + supertypes.reject { |s| s.equal?(named) }
                    else
                      supertypes
                    end
                  else
                    supertypes
                  end
        ordered.each do |supertype|
          hit = Array(supertype.attributes).find do |attr|
            attr.instance_of?(Model::Declarations::Attribute) &&
              attr.id&.safe_downcase == key
          end
          return hit if hit
        end
        nil
      end

      def redeclaration_supertype_id(attribute)
        reference = attribute.supertype_attribute
        return nil unless reference

        group = reference.respond_to?(:ref) ? reference.ref : nil
        return nil unless group.respond_to?(:entity) &&
          group.entity.respond_to?(:id)

        group.entity.id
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
