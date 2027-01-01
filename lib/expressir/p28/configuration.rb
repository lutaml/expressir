# frozen_string_literal: true

require "moxml"

module Expressir
  module P28
    # The binding configuration (TODO.p28/05): ISO 10303-28:2007
    # clause 10 (the configuration language) applied over the clause 8
    # configured XML Schema binding and the clause 9 instance encoding.
    #
    # Clause 10.1-10.3: the configuration element, its options and the
    # scoping elements (option, type, entity, attribute, inverse,
    # aggregate, schema, uosElement, uosEntity, rootEntity) parse with
    # directive validation; a configuration with no directive deviating
    # from the defaults is the default binding (clause 8 preamble).
    #
    # Clause 10.2.26: select is a whitespace list of patterns, matched
    # case-insensitively unless naming-convention="preserve-case".
    # Clause 10.2: precedence is attribute > type > entity > option;
    # when two directives conflict at the same level the standard leaves
    # the result undefined, so the last matching directive in document
    # order wins here (includes expand before their including file).
    #
    # Applied in this implementation: naming-convention and name
    # renames (10.2.1/10.2.14), exp-attribute incl. attribute-content,
    # attribute-tag, double-tag (aggregates included), type-tag (named
    # non-entity data types included), no-tag and no-tag-simple
    # (10.2.5/9.4/10.5.1), content and use-id (10.2.3/10.2.10/9.4.1),
    # tagless (10.2.8/9.8), map (10.2.13), keep/keep-all
    # (10.2.11/10.2.12), exp-type (10.2.2), use (10.2.20), notation
    # (10.2.16), facet (10.2.22), inheritance (10.2.15), flatten and
    # aggregate-content incl. nested aggregates and the aggregate
    # element (10.2.4/10.2.9/10.3.6), tag-source/tag-values (10.2.17),
    # ref (10.2.19), implementation (10.2.21), generate-keys
    # (10.2.23), inverse (10.3.5), synthetic/new entity types
    # (10.3.3), and the schema/uosElement/uosEntity/rootEntity
    # directives (10.3.7-10.3.10). The D-04 residuals are closed:
    # map="xs:year" uses the P28::Year extension lexical mapping, and
    # external schema content (implementation, ref, containerObject
    # implementation) is exposed through P28::Validation.
    class Configuration
      CONFIG_NS = "urn:iso10303-28:ex"
      NAMING_CONVENTIONS = %w[initial-upper camel-case preserve-case].freeze
      EXP_TYPES = %w[root value unspecified].freeze
      CONTENTS = %w[value ref unspecified].freeze
      EXP_ATTRIBUTES = %w[
        double-tag attribute-tag type-tag no-tag no-tag-simple
        unspecified attribute-content
      ].freeze
      GLOBAL_ATTRIBUTES = %w[double-tag attribute-tag attribute-content].freeze
      TAGLESS_VALUES = %w[true false unspecified].freeze
      KEEP_ALL_VALUES = %w[derive inverse derive-inverse].freeze
      USE_VALUES = %w[optional required].freeze
      FORM_DEFAULTS = %w[qualified unqualified].freeze
      BOOLEAN_STRINGS = { "true" => true, "false" => false }.freeze
      PATTERN_QUANTIFIERS = %w[* +].freeze

      # 10.2.13.1-4: the permitted map values per fundamental type.
      MAP_ALLOWED = {
        binary: %w[xs:hexBinary xs:base64Binary].freeze,
        integer: %w[
          xs:integer xs:decimal xs:long xs:int xs:short xs:byte
          xs:unsignedLong xs:nonNegativeInteger xs:nonPositiveInteger
          xs:positiveInteger xs:negativeInteger xs:year
        ].freeze,
        real: %w[xs:double xs:decimal xs:float].freeze,
        number: %w[xs:double xs:decimal xs:float].freeze,
        string: %w[
          xs:string xs:language xs:Name xs:QName xs:NMTOKEN xs:anyURI
        ].freeze,
      }.freeze

      # 10.2.13 values whose XML lexical values contain no whitespace
      # (8.2.2: a mapped base type defaults tagless to true).
      WHITESPACE_FREE_MAPS = %w[
        xs:hexBinary xs:base64Binary xs:integer xs:decimal xs:long xs:int
        xs:short xs:byte xs:unsignedLong xs:nonNegativeInteger
        xs:nonPositiveInteger xs:positiveInteger xs:negativeInteger xs:year
        xs:double xs:float xs:language xs:Name xs:QName xs:NMTOKEN xs:anyURI
      ].freeze

      # --- clause 10.3 scoping elements ---------------------------------
      # The directive attributes keep the clause 10 names (select, map);
      # the Struct member names mirror the XML attribute names.
      # rubocop:disable Lint/StructNewOverride

      OptionDirective = Struct.new(
        :inheritance, :exp_type, :entity_attribute, :concrete_attribute,
        :tagless, :naming_convention, :keep_all, :generate_keys,
        keyword_init: true
      )

      TypeDirective = Struct.new(
        :select, :name, :map, :exp_type, :tagless, :notation, :keep,
        :flatten, :aggregates, keyword_init: true
      )

      EntityDirective = Struct.new(
        :select, :synthetic, :name, :inheritance, :exp_type, :content,
        :exp_attribute, :tagless, :keep, :map, :tag_source, :tag_values,
        :new, :implementation, :facet, :attributes, :inverses,
        keyword_init: true
      )

      AttributeDirective = Struct.new(
        :select, :new, :name, :exp_attribute, :content, :aggregate_content,
        :map, :use_id, :keep, :tagless, :notation, :flatten, :ref, :use,
        :implementation, :aggregates, keyword_init: true
      )

      InverseDirective = Struct.new(
        :select, :invert, :name, :exp_attribute, :content, :tagless, :map,
        :keep, :min_occurs, :max_occurs, :ref, keyword_init: true
      )

      AggregateDirective = Struct.new(
        :name, :content, :tagless, :use_id, :flatten, :aggregates,
        keyword_init: true
      )

      SchemaDirective = Struct.new(
        :target_namespace, :element_form_default, :attribute_form_default,
        :default_root_object_type, :default_object_type, :schema_version,
        :embed_schema_items, :namespaces, :includes, :container_object,
        :additional_objects, keyword_init: true
      )

      NamespaceDirective = Struct.new(:uri, :prefix, keyword_init: true)
      SchemaIncludeDirective = Struct.new(:urn, :schema_location,
                                          keyword_init: true)
      IncludeDirective = Struct.new(:configuration, keyword_init: true)
      ContainerObjectDirective = Struct.new(:name, :implementation,
                                            keyword_init: true)
      AdditionalObjectDirective = Struct.new(:name, :implementation,
                                             keyword_init: true)
      AddAttributeDirective = Struct.new(:name, :attributes, keyword_init: true)
      NamedDirective = Struct.new(:name, :added_attributes,
                                  keyword_init: true)
      # rubocop:enable Lint/StructNewOverride

      # Internal accumulator for one configuration element.
      class ParseContext
        attr_accessor :options, :schema_directive, :uos_element,
                      :uos_entity, :root_entity, :seen_option_attrs
        attr_reader :types, :entities, :includes

        def initialize
          @types = []
          @entities = []
          @includes = []
          @seen_option_attrs = {}
        end
      end

      CONFIGURATION_ATTRS = %w[
        id schema targetNamespace configuration-location
      ].freeze
      OPTION_ATTRS = %w[
        inheritance exp-type entity-attribute concrete-attribute tagless
        naming-convention keep-all generate-keys
      ].freeze
      TYPE_ATTRS = %w[
        select name map exp-type tagless notation keep flatten
      ].freeze
      ENTITY_ATTRS = %w[
        select synthetic inheritance name tag-source tag-values map exp-type
        content exp-attribute tagless keep new implementation facet
      ].freeze
      ATTRIBUTE_ATTRS = %w[
        select new name exp-attribute content aggregate-content map use-id
        keep tagless notation flatten ref use implementation
      ].freeze
      INVERSE_ATTRS = %w[
        select name exp-attribute content tagless invert map keep minOccurs
        maxOccurs ref
      ].freeze
      AGGREGATE_ATTRS = %w[name content tagless use-id flatten].freeze
      SCHEMA_ATTRS = %w[
        targetNamespace elementFormDefault attributeFormDefault
        defaultRootObjectType defaultObjectType schema-version
        embed-schema-items
      ].freeze
      NAMESPACE_ATTRS = %w[alias prefix].freeze
      SCHEMA_INCLUDE_ATTRS = %w[urn schema-location].freeze
      CONTAINER_ATTRS = %w[name implementation].freeze
      NAMED_ATTRS = %w[name].freeze

      attr_reader :id, :schema, :configuration_location, :options, :types,
                  :entities, :schema_directive, :uos_element, :uos_entity,
                  :root_entity, :includes, :source_xml, :root_target_namespace

      # rubocop:disable-next Metrics/ParameterLists
      def initialize(id: nil, schema: nil, root_target_namespace: nil,
                     configuration_location: nil, options: nil,
                     types: [], entities: [], schema_directive: nil,
                     uos_element: nil, uos_entity: nil, root_entity: nil,
                     includes: [], source_xml: nil)
        @id = id
        @schema = schema
        @root_target_namespace = root_target_namespace
        @configuration_location = configuration_location
        @options = options || OptionDirective.new
        @types = types
        @entities = entities
        @schema_directive = schema_directive
        @uos_element = uos_element
        @uos_entity = uos_entity
        @root_entity = root_entity
        @includes = includes
        @source_xml = source_xml
      end

      # 8.7.2: the target namespace URI from the configuration element
      # or its schema configuration directive.
      def target_namespace
        root_target_namespace || schema_directive&.target_namespace
      end

      # 10.2.14: initial-upper is the default.
      def naming_convention
        options.naming_convention || "initial-upper"
      end

      # Clause 8 preamble: the configured binding applies only when a
      # directive deviates from its default value; otherwise clause 7
      # (the default binding) applies.
      def configured?
        return true if root_target_namespace
        return true if schema_non_default?
        return true if uos_element && uos_element.name != "uos"
        return true if uos_entity || root_entity
        return true if option_non_default?
        return true if types.any? { |type| type_non_default?(type) }
        return true if entities.any? { |entity| entity_non_default?(entity) }

        false
      end

      def empty?
        !configured?
      end

      # -- naming (10.2.1, 10.2.14, 8.1.2) ------------------------------

      # 8.1.2: identifier conversion under the configured naming
      # convention, then the XML-name rule for identifiers beginning
      # with "xml" (any case) -> "x-m-l".
      def xml_name(express_id, convention = naming_convention)
        mapped = base_xml_name(express_id.to_s, convention)
        mapped.sub(/\Axml/i, "x-m-l")
      end

      # 10.2.1: the name directive is used verbatim and overrides the
      # naming convention.
      def name_for(express_id, kind:, entity_ids: [], attribute_id: nil,
                   declaring_entity: nil)
        directive =
          case kind
          when :entity then entity_directive_for(express_id)
          when :type then type_directive_for(express_id)
          when :attribute
            attribute_directives_for(
              attribute_id: attribute_id || express_id,
              entity_ids: entity_ids, declaring_entity: declaring_entity
            ).last
          end
        directive&.name || xml_name(express_id)
      end

      # Public identifier comparison matching the select pattern case
      # rules (10.2.26).
      def same_identifier?(left, right)
        identifier_equal?(left, right)
      end

      # -- scoping lookups (10.2, 10.2.26) -------------------------------

      def entity_directive_for(entity_id)
        return nil unless entity_id

        entities.reverse.find do |directive|
          next if directive.new

          directive.select && select_matches?(directive.select, entity_id)
        end
      end

      def type_directive_for(type_id)
        return nil unless type_id

        types.reverse.find do |directive|
          select_matches?(directive.select, type_id)
        end
      end

      def attribute_directives_for(attribute_id:, entity_ids: [],
                                   declaring_entity: nil)
        candidates = Array(entity_ids).compact.map(&:to_s)
        candidates << declaring_entity.to_s if declaring_entity
        candidates.uniq!
        matches = []
        entities.each do |entity_directive|
          next unless entity_directive.select
          next if entity_directive.new &&
            candidates.none? do |entity_id|
              identifier_equal?(entity_directive.name, entity_id)
            end
          next unless candidates.any? do |entity_id|
            select_matches?(entity_directive.select, entity_id)
          end

          entity_directive.attributes.each do |attribute_directive|
            if attribute_directive.new
              next unless attribute_directive.name &&
                identifier_equal?(attribute_directive.name, attribute_id)

              matches << attribute_directive
              next
            end
            next unless attribute_directive.select
            next unless attribute_select_matches?(
              attribute_directive.select, attribute_id, candidates
            )

            matches << attribute_directive
          end
        end
        matches
      end

      # 10.2.26 pattern match.
      def select_matches?(select, identifier)
        return false unless select && identifier

        select.to_s.split(/\s+/).reject(&:empty?).any? do |pattern|
          pattern_regex(pattern).match?(identifier.to_s)
        end
      end

      # -- effective directives (10.2 precedence) ------------------------

      # 10.5.1: exp-attribute applicability. Entity-typed attributes
      # default double-tag; all others attribute-tag (10.2.5). The
      # attribute-tag value applies to entity attributes only when
      # explicitly given for the attribute.
      def exp_attribute_for(type_kind:, entity_ids: [], attribute_id: nil,
                            declaring_entity: nil)
        explicit = attribute_option(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity, &:exp_attribute
        )
        return explicit if explicit

        entity_value = entity_option(entity_ids, &:exp_attribute)
        if entity_value == "attribute-tag"
          return entity_value unless type_kind == :entity
        elsif %w[attribute-content double-tag].include?(entity_value)
          return entity_value
        end

        if type_kind == :entity
          options.entity_attribute || "double-tag"
        else
          options.concrete_attribute || "attribute-tag"
        end
      end

      # 10.5.2: content (value | ref | unspecified).
      def content_for(entity_ids: [], attribute_id: nil,
                      declaring_entity: nil)
        value = attribute_option(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity, &:content
        )
        return value if value

        entity_option(entity_ids, &:content)
      end

      # 10.2.10 / 10.5.2: use-id (default false).
      def use_id_for(entity_ids: [], attribute_id: nil,
                     declaring_entity: nil)
        value = attribute_option(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity, &:use_id
        )
        value.nil? ? false : value
      end

      # 10.2.8 / 10.5.5: tagless resolution; type_ids is the ordered
      # chain from the declared type to its fundamental primitive.
      # +aggregate_depth+ selects a nested aggregate directive
      # (10.3.6).
      def tagless_for(default:, type_ids: [], entity_ids: [], attribute_id: nil,
                      declaring_entity: nil, aggregate_depth: 0)
        if aggregate_depth.positive?
          aggregate = aggregate_directive_for(
            attribute_id: attribute_id, entity_ids: entity_ids,
            declaring_entity: declaring_entity, type_ids: type_ids,
            depth: aggregate_depth - 1
          )
          value = aggregate&.tagless
          unless value.nil? || value == "unspecified"
            return value == "true"
          end
        end
        value = attribute_option(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity, &:tagless
        )
        value ||= type_option(type_ids, &:tagless)
        value ||= entity_option(entity_ids, &:tagless)
        value ||= options.tagless
        return default if value.nil? || value == "unspecified"

        value == "true"
      end

      # 10.2.10: use-id on a nested aggregate directive (10.3.6).
      def aggregate_use_id?(attribute_id: nil, entity_ids: [],
                               declaring_entity: nil, type_ids: [],
                               depth: 0)
        aggregate = aggregate_directive_for(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity, type_ids: type_ids,
          depth: depth
        )
        aggregate&.use_id == true
      end

      # 10.3.6: aggregate element name for the nested level.
      def aggregate_name_for(attribute_id: nil, entity_ids: [],
                             declaring_entity: nil, type_ids: [],
                             depth: 0)
        aggregate = aggregate_directive_for(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity, type_ids: type_ids,
          depth: depth
        )
        aggregate&.name
      end

      # 10.2.9 / 10.5.6: flatten (default true). +aggregate_depth+ 0 is
      # the attribute/type occurrence; 1.. are the nested aggregate
      # directives (10.3.6).
      def flatten_for(type_ids: [], entity_ids: [], attribute_id: nil,
                      declaring_entity: nil, aggregate_depth: 0)
        if aggregate_depth.positive?
          aggregate = aggregate_directive_for(
            attribute_id: attribute_id, entity_ids: entity_ids,
            declaring_entity: declaring_entity, type_ids: type_ids,
            depth: aggregate_depth - 1
          )
          return aggregate.flatten unless aggregate&.flatten.nil?
        end

        value = attribute_option(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity, &:flatten
        )
        if value.nil? && aggregate_depth.zero?
          value = type_option(type_ids, &:flatten)
        end
        value.nil? || value
      end

      # 10.2.13 / 10.5.4: map for an attribute or defined type.
      def map_for(type_ids: [], entity_ids: [], attribute_id: nil,
                  declaring_entity: nil)
        value = attribute_option(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity, &:map
        )
        value ||= type_option(type_ids, &:map)
        value
      end

      # A map directive given explicitly on the attribute element
      # (8.6.4.1: it overrides the named data type at the accessor).
      def explicit_attribute_map(attribute_id:, entity_ids: [],
                                 declaring_entity: nil)
        attribute_option(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity, &:map
        )
      end

      # 10.2.11: keep (explicit attributes default true).
      def attribute_kept?(attribute_id:, entity_ids: [], declaring_entity: nil)
        value = attribute_option(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity, &:keep
        )
        value.nil? || value
      end

      def entity_kept?(entity_id)
        directive = entity_directive_for(entity_id)
        directive&.keep.nil? || directive.keep
      end

      def type_kept?(type_id)
        directive = type_directive_for(type_id)
        directive&.keep.nil? || directive.keep
      end

      # 10.2.20: use (nil when not configured).
      def use_for(entity_ids: [], attribute_id: nil, declaring_entity: nil)
        attribute_option(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity, &:use
        )
      end

      # 10.2.16 / 10.5.8: notation.
      def notation_for(type_ids: [], entity_ids: [], attribute_id: nil,
                       declaring_entity: nil)
        value = attribute_option(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity, &:notation
        )
        value ||= type_option(type_ids, &:notation)
        value
      end

      # 10.2.2 / 10.5.3: exp-type.
      def exp_type_for_entity(entity_ids)
        value = entity_option(entity_ids, &:exp_type)
        return value if value
        return options.exp_type if options.exp_type &&
          options.exp_type != "unspecified"

        "unspecified"
      end

      def exp_type_for_type(type_ids)
        value = type_option(type_ids, &:exp_type)
        return value if value
        return options.exp_type if options.exp_type &&
          options.exp_type != "unspecified"

        "unspecified"
      end

      # 10.2.15: inheritance (default false).
      def inheritance_for(entity_ids)
        value = entity_option(entity_ids, &:inheritance)
        value.nil? ? (options.inheritance || false) : value
      end

      # 10.2.22: facet string on the entity complexType.
      def facet_for(entity_id)
        directive = entity_directive_for(entity_id)
        directive&.facet
      end

      # 10.2.17: tag-source / tag-values.
      def tag_source_for(entity_id)
        directive = entity_directive_for(entity_id)
        directive&.tag_source
      end

      def tag_values_for(entity_id)
        directive = entity_directive_for(entity_id)
        directive&.tag_values
      end

      # 10.3.3.1: synthetic entity directives (select carries the
      # instantiated entity list).
      def synthetic_directives
        entities.select(&:synthetic)
      end

      # 10.3.3.2: new entity directives (new="true").
      def new_entity_directives
        entities.select(&:new)
      end

      # 10.3.5: inverse directives scoped to an associated entity.
      def inverse_directives_for(entity_id)
        entities.select do |directive|
          directive.select && select_matches?(directive.select, entity_id)
        end.flat_map(&:inverses)
      end

      # 10.3.5/10.5.9: the inverse directive (and its scoping
      # associated-entity directive) that inverts the explicit
      # attribute +attribute_id+ of +owning_entity_id+, if any.
      def inversion_for(owning_entity_id, attribute_id)
        entities.each do |directive|
          next unless directive.select

          directive.inverses.each do |inverse|
            next unless inverse.invert

            owner, attribute = inverse.invert.split(".", 2)
            next unless owner && attribute

            if identifier_equal?(owner, owning_entity_id) &&
                identifier_equal?(attribute, attribute_id)
              return { inverse: inverse, associated: directive }
            end
          end
        end
        nil
      end

      # 10.5.9: keep on the inverse directive governs the inverted
      # explicit attribute; an explicit attribute keep wins.
      def inverted_attribute_kept?(owning_entity_id, attribute_id)
        inversion = inversion_for(owning_entity_id, attribute_id)
        return true unless inversion

        attribute_keep = attribute_option(
          attribute_id: attribute_id, entity_ids: [owning_entity_id],
          declaring_entity: owning_entity_id, &:keep
        )
        return attribute_keep unless attribute_keep.nil?

        inverse_keep = inversion[:inverse].keep
        inverse_keep.nil? ? false : inverse_keep
      end

      # 10.2.19 / 10.5.10: explicit ref option for an attribute.
      def ref_for_attribute(attribute_id:, entity_ids: [], declaring_entity: nil)
        attribute_option(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity, &:ref
        )
      end

      # 10.2.21 / 10.5.12: implementation on entity or attribute.
      def implementation_for_entity(entity_id)
        entity_directive_for(entity_id)&.implementation
      end

      def implementation_for_attribute(attribute_id:, entity_ids: [],
                                       declaring_entity: nil)
        attribute_option(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity, &:implementation
        )
      end

      # 10.2.4 / 10.3.6: aggregate-content is equivalent to the
      # innermost nested aggregate element carrying the content
      # value; an explicit aggregate element content wins.
      def aggregate_content_for(attribute_id:, entity_ids: [],
                                declaring_entity: nil)
        directive = attribute_directive_for(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity
        )
        if directive
          chain = aggregate_chain(directive.aggregates)
          chain.reverse_each do |aggregate|
            return aggregate.content if aggregate.content
          end
          return directive.aggregate_content if directive.aggregate_content
        end
        nil
      end

      # 10.3.6: the aggregate directive at +depth+ (0 = the first
      # nested aggregate level) for an attribute or defined type.
      def aggregate_directive_for(attribute_id: nil, entity_ids: [],
                                  declaring_entity: nil, type_ids: [],
                                  depth: 0)
        if attribute_id
          directive = attribute_directive_for(
            attribute_id: attribute_id, entity_ids: entity_ids,
            declaring_entity: declaring_entity
          )
          return aggregate_node(directive.aggregates, depth) if directive
        end
        Array(type_ids).compact.each do |type_id|
          types.reverse_each do |type_directive|
            next unless select_matches?(type_directive.select, type_id)

            node = aggregate_node(type_directive.aggregates, depth)
            return node if node
          end
        end
        nil
      end

      # 10.3.7 / 10.3.8-10.3.10: schema-level object names.
      def schema_namespaces
        schema_directive ? schema_directive.namespaces : []
      end

      def schema_includes
        schema_directive ? schema_directive.includes : []
      end

      def container_object
        schema_directive&.container_object
      end

      def additional_objects
        schema_directive ? schema_directive.additional_objects : []
      end

      def additional_object(name)
        additional_objects.find { |object| identifier_equal?(object.name, name) }
      end

      def default_object_type
        schema_directive&.default_object_type
      end

      def default_root_object_type
        schema_directive&.default_root_object_type
      end

      # The generic entity data type/instance element name: 8.5.3.3
      # (uosEntity) or the 10.3.7 defaultObjectType alias.
      def generic_entity_name
        uos_entity&.name || default_object_type
      end

      # The root entity data type/instance element name: 8.5.3.4
      # (rootEntity) or the 10.3.7 defaultRootObjectType alias.
      def root_entity_name
        root_entity&.name || default_root_object_type
      end

      # 10.5.1 applicability shared by the uos and xsd faces: the
      # effective exp-attribute value for a data-type face.
      def applied_exp_attribute(exp_attribute, entity:, simple:, named:)
        case exp_attribute
        when "no-tag"
          entity ? "no-tag" : "attribute-tag"
        when "type-tag"
          named ? "type-tag" : "attribute-tag"
        when "no-tag-simple"
          simple ? "no-tag-simple" : "attribute-tag"
        when "double-tag"
          "double-tag"
        else
          exp_attribute
        end
      end

      def named_type?(info)
        return true if info.entity? || info.enumeration?
        return true if !info.defined_type.nil?
        return named_type?(info.base) if info.aggregate? && info.base

        false
      end

      # 10.2.23: generate-keys (8.4.6: false is the default).
      def generate_keys?
        options.generate_keys == true
      end

      # 10.2.12: keep-all (derive, inverse, derive-inverse).
      def keep_all_includes?(kind)
        value = options.keep_all
        return false unless value

        value.to_s.split("-").include?(kind.to_s)
      end

      # 10.5.9/10.2.11: INVERSE attributes are excluded by default;
      # an inverse directive select (or keep-all) keeps them.
      def inverse_attribute_kept?(entity_id, inverse_id)
        directive = inverse_directives_for(entity_id).find do |inverse|
          inverse.select && select_matches?(inverse.select, inverse_id)
        end
        return directive.keep unless directive.nil? || directive.keep.nil?
        return true if keep_all_includes?(:inverse)

        false
      end

      def inverse_directive_for(entity_id, inverse_id)
        inverse_directives_for(entity_id).find do |inverse|
          inverse.select && select_matches?(inverse.select, inverse_id)
        end
      end

      # 10.3.5: inverse directives that use invert="owner.attr".
      def invert_directives
        entities.flat_map do |directive|
          directive.inverses.filter_map do |inverse|
            next unless inverse.invert

            { directive: directive, inverse: inverse }
          end
        end
      end

      def invert_directives_for(associated_entity_id)
        invert_directives.select do |entry|
          entry[:directive].select &&
            select_matches?(entry[:directive].select, associated_entity_id)
        end
      end

      # 10.3.7: schema element options.
      def element_form_default
        schema_directive&.element_form_default || "unqualified"
      end

      def attribute_form_default
        schema_directive&.attribute_form_default || "unqualified"
      end

      def embed_schema_items?
        schema_directive&.embed_schema_items == true
      end

      def schema_version
        schema_directive&.schema_version
      end

      # 10.3.8 / 8.8: the context-schema uos element name.
      def uos_element_name
        uos_element&.name || "uos"
      end

      # 10.2.13 validation against the fundamental EXPRESS type.
      def validate_map!(map, fundamental)
        return if map.nil?

        allowed = MAP_ALLOWED[fundamental]
        return if allowed&.include?(map)

        label = fundamental ? fundamental.to_s.upcase : "this data type"
        raise Expressir::UsageError,
              "map '#{map}' is not permitted for EXPRESS #{label}"
      end

      def whitespace_free_map?(map)
        WHITESPACE_FREE_MAPS.include?(map)
      end

      # 10.2.13.2: whether any map directive selects the xs:year
      # extension lexical mapping (see Expressir::P28::Year). Entity
      # map values name a complexType base (10.2.13), not an EXPRESS
      # data type map, so they are not scanned.
      def year_map?
        return true if types.any? { |directive| directive.map == "xs:year" }

        entities.any? do |directive|
          Array(directive.attributes).any? do |attribute|
            attribute.map == "xs:year"
          end ||
            Array(directive.inverses).any? do |inverse|
              inverse.map == "xs:year"
            end
        end
      end

      # -- clause 10.1 include resolution --------------------------------

      def resolve_includes(configurations = {}, visited = {})
        return self if includes.empty?

        if visited[id]
          raise Expressir::UsageError,
                "configuration include cycle at '#{id}'"
        end
        visited = visited.merge(id => true)

        merged_types = []
        merged_entities = []
        merged_options = OptionDirective.new
        merged_schema = schema_directive
        merged_uos = uos_element
        merged_uos_entity = uos_entity
        merged_root_entity = root_entity

        includes.each do |include|
          target = configurations[include.configuration]
          unless target
            raise Expressir::UsageError,
                  "include references unknown configuration " \
                  "'#{include.configuration}'"
          end
          if target.configuration_location && target.empty?
            raise Expressir::UsageError,
                  "cannot include by-reference configuration " \
                  "'#{include.configuration}'"
          end

          resolved = target.resolve_includes(configurations, visited)
          merged_types.concat(resolved.types)
          merged_entities.concat(resolved.entities)
          merged_options = merge_options(merged_options, resolved.options)
          merged_schema ||= resolved.schema_directive
          merged_uos ||= resolved.uos_element
          merged_uos_entity ||= resolved.uos_entity
          merged_root_entity ||= resolved.root_entity
        end

        merged_types.concat(types)
        merged_entities.concat(entities)
        merged_options = merge_options(merged_options, options)

        Configuration.new(
          id: id, schema: schema,
          root_target_namespace: root_target_namespace,
          configuration_location: configuration_location,
          options: merged_options, types: merged_types,
          entities: merged_entities,
          schema_directive: merged_schema, uos_element: merged_uos,
          uos_entity: merged_uos_entity, root_entity: merged_root_entity,
          includes: [], source_xml: source_xml
        )
      end

      EMPTY_SLOT = :__expressir_p28_empty_configuration__

      class << self
        # A configuration with no directives: the derivation must be
        # byte-identical to the unconfigured default binding (clause 8:
        # configuration absent or only default-valued => clause 7).
        def empty
          Expressir::Context.local(EMPTY_SLOT) { new }
        end

        # Parses the clause 10 configuration document: a standalone
        # <configuration> element or an iso_10303_28 document holding
        # one or more configuration elements. Sibling configuration
        # elements in the same envelope resolve includes.
        def parse(xml, configurations: {}, id: nil)
          doc = Moxml::Context.new.parse(xml)
          root = doc.root
          node = find_configuration_node(root, id)
          unless node
            raise Expressir::UsageError,
                  "configuration document root must be ex:configuration"
          end

          if configurations.empty? && root&.name == "iso_10303_28"
            configurations = parse_envelope(xml)
          end
          parse_element(node).resolve_includes(configurations)
        end

        # Parses every <configuration> element of an iso_10303_28
        # document (clause 9.2.4), keyed by configuration id.
        def parse_envelope(xml)
          root = Moxml::Context.new.parse(xml).root
          unless root&.name == "iso_10303_28"
            raise Expressir::UsageError,
                  "not an iso_10303_28 document (root '#{root&.name}')"
          end

          elems(root).select { |node| node.name == "configuration" }
            .to_h do |node|
              config = parse_element(node)
              [config.id, config]
            end
        end

        def find_configuration_node(root, id)
          return root if root&.name == "configuration"
          return nil unless root&.name == "iso_10303_28"

          configs = elems(root).select { |n| n.name == "configuration" }
          id ? configs.find { |n| attr_value(n, "id") == id } : configs.first
        end

        def parse_element(node)
          attrs = validate_attributes!(node, CONFIGURATION_ATTRS)
          id = required_attr!(node, "id", "configuration")
          location = attrs["configuration-location"]
          children = elems(node)
          if location && (children.any? || !node.text.to_s.strip.empty?)
            raise Expressir::UsageError,
                  "by-reference configuration '#{id}' must be empty"
          end

          context = ParseContext.new
          children.each { |child| parse_child(context, child) }

          new(
            id: id, schema: attrs["schema"],
            root_target_namespace: attrs["targetNamespace"],
            configuration_location: location,
            options: context.options,
            types: context.types,
            entities: context.entities,
            schema_directive: context.schema_directive,
            uos_element: context.uos_element,
            uos_entity: context.uos_entity,
            root_entity: context.root_entity,
            includes: context.includes,
            source_xml: node.to_xml
          )
        end

        private

        def parse_child(context, node)
          case node.name
          when "include" then parse_include(context, node)
          when "option" then parse_option(context, node)
          when "type" then context.types << parse_type(node)
          when "entity" then context.entities << parse_entity(node)
          when "schema" then parse_schema(context, node)
          when "uosElement"
            context.uos_element = parse_named(node, "uosElement")
          when "uosEntity"
            context.uos_entity = parse_named(node, "uosEntity")
          when "rootEntity"
            context.root_entity = parse_named(node, "rootEntity")
          else
            raise Expressir::UsageError,
                  "unknown configuration directive element '#{node.name}'"
          end
        end

        def parse_include(context, node)
          attrs = validate_attributes!(node, %w[configuration])
          check_empty_content!(node, "include")
          config_ref = attrs["configuration"]
          unless config_ref
            raise Expressir::UsageError,
                  "include requires a configuration attribute"
          end

          context.includes << IncludeDirective.new(configuration: config_ref)
        end

        def parse_option(context, node)
          attrs = validate_attributes!(node, OPTION_ATTRS)
          check_empty_content!(node, "option")
          attrs.each_key do |name|
            if context.seen_option_attrs[name]
              raise Expressir::UsageError,
                    "multiple option elements specify attribute '#{name}'"
            end
            context.seen_option_attrs[name] = true
          end
          parsed = OptionDirective.new(
            inheritance: boolean_value(attrs, "inheritance"),
            exp_type: enum_value(attrs, "exp-type", EXP_TYPES),
            entity_attribute: enum_value(
              attrs, "entity-attribute", GLOBAL_ATTRIBUTES
            ),
            concrete_attribute: enum_value(
              attrs, "concrete-attribute", GLOBAL_ATTRIBUTES
            ),
            tagless: enum_value(attrs, "tagless", TAGLESS_VALUES),
            naming_convention: enum_value(
              attrs, "naming-convention", NAMING_CONVENTIONS
            ),
            keep_all: enum_value(attrs, "keep-all", KEEP_ALL_VALUES),
            generate_keys: boolean_value(attrs, "generate-keys"),
          )
          context.options = if context.options
                              merge_options(context.options,
                                            parsed)
                            else
                              parsed
                            end
        end

        def parse_type(node)
          attrs = validate_attributes!(node, TYPE_ATTRS)
          select = required_attr!(node, "select", "type")
          aggregates = []
          elems(node).each do |child|
            unless child.name == "aggregate"
              raise Expressir::UsageError,
                    "unknown element '#{child.name}' in type"
            end

            aggregates << parse_aggregate(child)
          end
          if aggregates.length > 1
            raise Expressir::UsageError,
                  "type element permits at most one aggregate child"
          end

          TypeDirective.new(
            select: select,
            name: attrs["name"],
            map: attrs["map"],
            exp_type: enum_value(attrs, "exp-type", EXP_TYPES),
            tagless: enum_value(attrs, "tagless", TAGLESS_VALUES),
            notation: attrs["notation"],
            keep: boolean_value(attrs, "keep"),
            flatten: boolean_value(attrs, "flatten"),
            aggregates: aggregates,
          )
        end

        def parse_entity(node)
          attrs = validate_attributes!(node, ENTITY_ATTRS)
          select = attrs["select"]
          synthetic = attrs["synthetic"]
          if select.nil? == synthetic.nil?
            raise Expressir::UsageError,
                  "entity requires exactly one of select and synthetic"
          end

          new_entity = boolean_value(attrs, "new") || false
          if new_entity && attrs["name"].nil?
            raise Expressir::UsageError,
                  "entity new=\"true\" requires a name"
          end
          if new_entity && select && select.split(/\s+/).reject(&:empty?).length != 1
            raise Expressir::UsageError,
                  "entity new=\"true\" requires a single select entity"
          end
          if synthetic && synthetic.split(/\s+/).reject(&:empty?).length < 2
            raise Expressir::UsageError,
                  "entity synthetic requires at least two entity names"
          end

          attributes = []
          inverses = []
          elems(node).each do |child|
            case child.name
            when "attribute" then attributes << parse_attribute(child)
            when "inverse" then inverses << parse_inverse(child)
            else
              raise Expressir::UsageError,
                    "unknown element '#{child.name}' in entity"
            end
          end

          EntityDirective.new(
            select: select,
            synthetic: synthetic,
            name: attrs["name"],
            inheritance: boolean_value(attrs, "inheritance"),
            exp_type: enum_value(attrs, "exp-type", EXP_TYPES),
            content: enum_value(attrs, "content", CONTENTS),
            exp_attribute: enum_value(attrs, "exp-attribute",
                                      EXP_ATTRIBUTES),
            tagless: enum_value(attrs, "tagless", TAGLESS_VALUES),
            keep: boolean_value(attrs, "keep"),
            map: attrs["map"],
            tag_source: attrs["tag-source"],
            tag_values: attrs["tag-values"]&.split(/\s+/),
            new: new_entity,
            implementation: attrs["implementation"],
            facet: attrs["facet"],
            attributes: attributes,
            inverses: inverses,
          )
        end

        def parse_attribute(node)
          attrs = validate_attributes!(node, ATTRIBUTE_ATTRS)
          new_attribute = boolean_value(attrs, "new") || false
          if new_attribute
            if attrs["select"]
              raise Expressir::UsageError,
                    "attribute new=\"true\" must not specify select"
            end
            unless attrs["name"]
              raise Expressir::UsageError,
                    "attribute new=\"true\" requires a name"
            end
          elsif !attrs["select"]
            raise Expressir::UsageError,
                  "attribute requires a select attribute"
          end

          aggregates = []
          elems(node).each do |child|
            unless child.name == "aggregate"
              raise Expressir::UsageError,
                    "unknown element '#{child.name}' in attribute"
            end

            aggregates << parse_aggregate(child)
          end

          AttributeDirective.new(
            select: attrs["select"],
            new: new_attribute,
            name: attrs["name"],
            exp_attribute: enum_value(attrs, "exp-attribute",
                                      EXP_ATTRIBUTES),
            content: enum_value(attrs, "content", CONTENTS),
            aggregate_content: enum_value(attrs, "aggregate-content",
                                          CONTENTS),
            map: attrs["map"],
            use_id: boolean_value(attrs, "use-id"),
            keep: boolean_value(attrs, "keep"),
            tagless: enum_value(attrs, "tagless", TAGLESS_VALUES),
            notation: attrs["notation"],
            flatten: boolean_value(attrs, "flatten"),
            ref: attrs["ref"],
            use: enum_value(attrs, "use", USE_VALUES),
            implementation: attrs["implementation"],
            aggregates: aggregates,
          )
        end

        def parse_inverse(node)
          attrs = validate_attributes!(node, INVERSE_ATTRS)
          select = attrs["select"]
          invert = attrs["invert"]
          if select.nil? == invert.nil?
            raise Expressir::UsageError,
                  "inverse requires exactly one of select and invert"
          end
          if invert && attrs["name"].nil?
            raise Expressir::UsageError,
                  "inverse invert requires a name"
          end

          InverseDirective.new(
            select: select,
            invert: invert,
            name: attrs["name"],
            exp_attribute: enum_value(attrs, "exp-attribute",
                                      EXP_ATTRIBUTES),
            content: enum_value(attrs, "content", CONTENTS),
            tagless: enum_value(attrs, "tagless", TAGLESS_VALUES),
            map: attrs["map"],
            keep: boolean_value(attrs, "keep"),
            min_occurs: non_negative_integer(attrs, "minOccurs", 0),
            max_occurs: max_occurs_value(attrs, "maxOccurs", "unbounded"),
            ref: attrs["ref"],
          )
        end

        def parse_aggregate(node)
          attrs = validate_attributes!(node, AGGREGATE_ATTRS)
          nested = []
          elems(node).each do |child|
            unless child.name == "aggregate"
              raise Expressir::UsageError,
                    "unknown element '#{child.name}' in aggregate"
            end

            nested << parse_aggregate(child)
          end
          AggregateDirective.new(
            name: attrs["name"],
            content: enum_value(attrs, "content", CONTENTS),
            tagless: enum_value(attrs, "tagless", TAGLESS_VALUES),
            use_id: boolean_value(attrs, "use-id"),
            flatten: boolean_value(attrs, "flatten"),
            aggregates: nested,
          )
        end

        def parse_schema(context, node)
          if context.schema_directive
            raise Expressir::UsageError,
                  "configuration contains more than one schema element"
          end

          attrs = validate_attributes!(node, SCHEMA_ATTRS)
          namespaces = []
          includes = []
          container = nil
          additional = []
          elems(node).each do |child|
            case child.name
            when "namespace" then namespaces << parse_namespace(child)
            when "include" then includes << parse_schema_include(child)
            when "containerObject"
              if container
                raise Expressir::UsageError,
                      "schema permits at most one containerObject"
              end
              container = parse_container_object(child)
            when "additionalObject"
              additional << parse_additional_object(child)
            else
              raise Expressir::UsageError,
                    "unknown element '#{child.name}' in schema"
            end
          end

          context.schema_directive = SchemaDirective.new(
            target_namespace: attrs["targetNamespace"],
            element_form_default: enum_value(attrs, "elementFormDefault",
                                             FORM_DEFAULTS),
            attribute_form_default: enum_value(attrs, "attributeFormDefault",
                                               FORM_DEFAULTS),
            default_root_object_type: attrs["defaultRootObjectType"],
            default_object_type: attrs["defaultObjectType"],
            schema_version: attrs["schema-version"],
            embed_schema_items: boolean_value(attrs, "embed-schema-items"),
            namespaces: namespaces,
            includes: includes,
            container_object: container,
            additional_objects: additional,
          )
        end

        def parse_namespace(node)
          attrs = validate_attributes!(node, NAMESPACE_ATTRS)
          check_empty_content!(node, "namespace")
          NamespaceDirective.new(uri: attrs["alias"], prefix: attrs["prefix"])
        end

        def parse_schema_include(node)
          attrs = validate_attributes!(node, SCHEMA_INCLUDE_ATTRS)
          check_empty_content!(node, "include")
          SchemaIncludeDirective.new(urn: attrs["urn"],
                                     schema_location: attrs["schema-location"])
        end

        def parse_container_object(node)
          attrs = validate_attributes!(node, CONTAINER_ATTRS)
          check_empty_content!(node, "containerObject")
          ContainerObjectDirective.new(name: required_attr!(node, "name",
                                                            "containerObject"),
                                       implementation: attrs["implementation"])
        end

        def parse_additional_object(node)
          attrs = validate_attributes!(node, CONTAINER_ATTRS)
          check_empty_content!(node, "additionalObject")
          AdditionalObjectDirective.new(
            name: required_attr!(node, "name", "additionalObject"),
            implementation: attrs["implementation"],
          )
        end

        def parse_named(node, element)
          validate_attributes!(node, NAMED_ATTRS)
          added = []
          elems(node).each do |child|
            unless child.name == "addAttribute"
              raise Expressir::UsageError,
                    "unknown element '#{child.name}' in #{element}"
            end

            added << AddAttributeDirective.new(
              name: attr_value(child, "name"),
              attributes: raw_attributes(child),
            )
          end
          NamedDirective.new(
            name: required_attr!(node, "name", element),
            added_attributes: added,
          )
        end

        # -- attribute/directive helpers -------------------------------

        def validate_attributes!(node, allowed)
          attrs = raw_attributes(node)
          attrs.each_key do |name|
            next if name.start_with?("xmlns")

            unless allowed.include?(name)
              raise Expressir::UsageError,
                    "unknown attribute '#{name}' on '#{node.name}'"
            end
          end
          attrs
        end

        def raw_attributes(node)
          node.attributes.to_h do |attribute|
            [attribute.name, attribute.value]
          end
        end

        def attr_value(node, name)
          node.attribute(name)&.value
        end

        def required_attr!(node, name, element)
          value = attr_value(node, name)
          return value if value && !value.empty?

          raise Expressir::UsageError,
                "#{element} requires a #{name} attribute"
        end

        def check_empty_content!(node, element)
          return if elems(node).empty? && node.text.to_s.strip.empty?

          raise Expressir::UsageError,
                "#{element} element must be empty"
        end

        def boolean_value(attrs, name)
          value = attrs[name]
          return nil if value.nil?

          BOOLEAN_STRINGS.fetch(value) do
            raise Expressir::UsageError,
                  "attribute '#{name}' must be true or false, got '#{value}'"
          end
        end

        def enum_value(attrs, name, allowed)
          value = attrs[name]
          return nil if value.nil?

          unless allowed.include?(value)
            raise Expressir::UsageError,
                  "attribute '#{name}' has unknown value '#{value}'"
          end
          value
        end

        def non_negative_integer(attrs, name, default)
          value = attrs[name]
          return default if value.nil?

          unless value.match?(/\A\d+\z/)
            raise Expressir::UsageError,
                  "attribute '#{name}' must be a non-negative integer"
          end
          value.to_i
        end

        def max_occurs_value(attrs, name, default)
          value = attrs[name]
          return default if value.nil?
          return "unbounded" if value == "unbounded"

          non_negative_integer(attrs, name, default)
        end

        def elems(node)
          node.children.grep(Moxml::Element)
        end

        def merge_options(base, override)
          members = OptionDirective.members
          values = members.to_h do |member|
            value = override[member]
            [member, value.nil? ? base[member] : value]
          end
          OptionDirective.new(**values)
        end
      end

      private

      def merge_options(base, override)
        members = OptionDirective.members
        values = members.to_h do |member|
          value = override[member]
          [member, value.nil? ? base[member] : value]
        end
        OptionDirective.new(**values)
      end

      def base_xml_name(express_id, convention)
        case convention
        when "camel-case"
          express_id.downcase.split("_")
            .map { |part| part.sub(/\A./, &:upcase) }.join
        when "preserve-case"
          express_id
        else
          express_id.downcase.sub(/\A./, &:upcase)
        end
      end

      def option_non_default?
        o = options
        o.inheritance == true ||
          present_enum?(o.exp_type, "unspecified") ||
          present_enum?(o.entity_attribute, "double-tag") ||
          present_enum?(o.concrete_attribute, "attribute-tag") ||
          present_enum?(o.tagless, "unspecified") ||
          present_enum?(o.naming_convention, "initial-upper") ||
          !o.keep_all.nil? ||
          o.generate_keys == true
      end

      def schema_non_default?
        s = schema_directive
        return false unless s

        !s.target_namespace.nil? ||
          present_enum?(s.element_form_default, "unqualified") ||
          present_enum?(s.attribute_form_default, "unqualified") ||
          !s.default_root_object_type.nil? ||
          !s.default_object_type.nil? ||
          !s.schema_version.nil? ||
          s.embed_schema_items == true ||
          s.namespaces.any? || s.includes.any? ||
          !s.container_object.nil? || s.additional_objects.any?
      end

      def present_enum?(value, default)
        !value.nil? && value != default
      end

      def type_non_default?(directive)
        directive.aggregates.any? { |a| aggregate_non_default?(a) } ||
          !directive.name.nil? || !directive.map.nil? ||
          present_enum?(directive.exp_type, "unspecified") ||
          present_enum?(directive.tagless, "unspecified") ||
          !directive.notation.nil? ||
          directive.keep == false || directive.flatten == false
      end

      def entity_non_default?(directive)
        directive.attributes.any? { |a| attribute_non_default?(a) } ||
          directive.inverses.any? ||
          !directive.synthetic.nil? || !directive.name.nil? ||
          directive.inheritance == true ||
          present_enum?(directive.exp_type, "unspecified") ||
          present_enum?(directive.content, "unspecified") ||
          present_enum?(directive.exp_attribute, "unspecified") ||
          present_enum?(directive.tagless, "unspecified") ||
          directive.keep == false || !directive.map.nil? ||
          !directive.tag_source.nil? || !directive.tag_values.nil? ||
          directive.new == true || !directive.implementation.nil? ||
          !directive.facet.nil?
      end

      def attribute_non_default?(directive)
        directive.aggregates.any? { |a| aggregate_non_default?(a) } ||
          directive.new == true || !directive.name.nil? ||
          present_enum?(directive.exp_attribute, "unspecified") ||
          present_enum?(directive.content, "unspecified") ||
          present_enum?(directive.aggregate_content, "unspecified") ||
          !directive.map.nil? || directive.use_id == true ||
          directive.keep == false ||
          present_enum?(directive.tagless, "unspecified") ||
          !directive.notation.nil? || directive.flatten == false ||
          !directive.ref.nil? || !directive.use.nil? ||
          !directive.implementation.nil?
      end

      def aggregate_non_default?(directive)
        directive.aggregates.any? { |a| aggregate_non_default?(a) } ||
          !directive.name.nil? ||
          present_enum?(directive.content, "unspecified") ||
          present_enum?(directive.tagless, "unspecified") ||
          directive.use_id == true || directive.flatten == false
      end

      # 10.2: attribute > type > entity > option. Each option lookup
      # skips directives where the option is absent or "unspecified".
      def attribute_directive_for(attribute_id:, entity_ids: [],
                                  declaring_entity: nil)
        return nil unless attribute_id

        attribute_directives_for(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity
        ).reverse.find(&:select)
      end

      # The leading aggregate directive chain (10.3.6): element 0
      # configures the first nested aggregate level, its aggregates
      # child the next, and so on.
      def aggregate_chain(aggregates)
        chain = []
        current = aggregates
        while current.is_a?(Array) && current.first
          chain << current.first
          current = current.first.aggregates
        end
        chain
      end

      def aggregate_node(aggregates, depth)
        aggregate_chain(aggregates)[depth]
      end

      def attribute_option(attribute_id:, entity_ids:, declaring_entity:)
        return nil unless attribute_id

        directives = attribute_directives_for(
          attribute_id: attribute_id, entity_ids: entity_ids,
          declaring_entity: declaring_entity
        )
        directives.reverse_each do |directive|
          value = yield(directive)
          return value if option_value?(value)
        end
        nil
      end

      def type_option(type_ids)
        Array(type_ids).compact.each do |type_id|
          types.reverse_each do |directive|
            next unless select_matches?(directive.select, type_id)

            value = yield(directive)
            return value if option_value?(value)
          end
        end
        nil
      end

      def entity_option(entity_ids)
        ids = Array(entity_ids).compact
        entities.reverse_each do |directive|
          next unless directive.select
          next if directive.new && ids.none? do |entity_id|
            identifier_equal?(directive.name, entity_id)
          end
          next unless ids.any? do |entity_id|
            select_matches?(directive.select, entity_id)
          end

          value = yield(directive)
          return value if option_value?(value)
        end
        nil
      end

      def option_value?(value)
        !value.nil? && value != "unspecified"
      end

      def attribute_select_matches?(select, attribute_id, entity_ids)
        select.to_s.strip.split(/\s+/).any? do |token|
          if token.include?(".")
            prefix, name = token.split(".", 2)
            identifier_equal?(name, attribute_id) &&
              entity_ids.any? { |entity_id| identifier_equal?(prefix, entity_id) }
          else
            identifier_equal?(token, attribute_id)
          end
        end
      end

      def identifier_equal?(left, right)
        return false unless left && right

        if naming_convention == "preserve-case"
          left.to_s == right.to_s
        else
          left.to_s.casecmp?(right.to_s)
        end
      end

      # 10.2.26/Table 9 pattern translation.
      def pattern_regex(pattern)
        source = pattern_source(pattern)
        flags = naming_convention == "preserve-case" ? 0 : Regexp::IGNORECASE
        Regexp.new("\\A#{source}\\z", flags)
      end

      def pattern_source(pattern)
        chars = pattern.chars
        tokens = []
        index = 0
        while index < chars.length
          token, index = pattern_token(chars, index)
          quantifier = chars[index]
          if PATTERN_QUANTIFIERS.include?(quantifier)
            tokens << pattern_quantified(token, quantifier)
            index += 1
          else
            tokens << token
          end
        end
        tokens.join
      end

      def pattern_token(chars, index)
        char = chars[index]
        case char
        when "?" then [".", index + 1]
        when "#" then ["\\d", index + 1]
        when "@" then ["_", index + 1]
        when "^", "⋀" then [pattern_letter_class(:upper), index + 1]
        when "!" then [pattern_negated_token(chars, index + 1), index + 2]
        else [Regexp.escape(char), index + 1]
        end
      end

      def pattern_negated_token(chars, index)
        next_char = chars[index]
        case next_char
        when "#" then "[^0-9]"
        when "@" then "[^_]"
        when "^", "⋀" then "[^A-Z]"
        else "[^#{Regexp.escape(next_char.to_s)}]"
        end
      end

      def pattern_letter_class(kind)
        if naming_convention == "preserve-case"
          kind == :upper ? "[A-Z]" : "[a-z]"
        else
          "[A-Za-z]"
        end
      end

      def pattern_quantified(token, quantifier)
        if token == "." && quantifier == "*"
          ".*?"
        elsif token == "." && quantifier == "+"
          ".+?"
        else
          "(?:#{token})#{quantifier}"
        end
      end
    end
  end
end
