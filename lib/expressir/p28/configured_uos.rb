# frozen_string_literal: true

require "base64"

module Expressir
  module P28
    # The configured unit-of-serialization faces (TODO.p28/05): the
    # clause 9 instance encodings under the clause 8/10 configuration.
    #
    # Writer/reader cover the applied directive set:
    # - naming-convention + name renames (10.2.1/10.2.14/8.1.2);
    # - exp-attribute: attribute-tag (9.4.3), double-tag (9.4.4),
    #   attribute-content (9.4.2), type-tag for entity-valued
    #   attributes (9.4.5), no-tag-simple (9.4.7);
    # - content ref/value and use-id (9.4.1/10.2.3/10.2.10), with
    #   exp-type root/value (10.2.2);
    # - tagless true/false: list of values / IDREFS (9.8.1/9.8.4) vs
    #   sequence of instance elements (9.8.2/9.8.7);
    # - map (10.2.13): xs:base64Binary binary encoding and the
    #   configured wrapper instance element names (7.4.1/8.4.1);
    # - keep="false" attributes are omitted (10.2.11);
    # - no-tag inlined associated accessors (9.4.6), tag-source element
    #   naming (9.3.1.2), type-tag on named non-entity data types
    #   (8.6.5/9.4.5), double-tag on aggregates (9.4.4), content="ref"
    #   on non-entity values (9.10.2) and attribute-content on
    #   sequence-of-elements aggregates (9.4.2);
    # - nested aggregates flatten/sequence-of-rows/aggregate-content and
    #   the aggregate element options (9.8.5/10.3.6), including ragged
    #   flatten="true" values via the 9.8.5.3 multi-dimensional
    #   representation (pos indices and maximum arraySize dimensions);
    # - synthetic entity elements (8.5.4.5) and new="true" entity
    #   instances (10.3.3.2), whose population record keyword is the
    #   new entity name and whose parameters are its configured
    #   attribute list;
    # - inverse (10.3.5/9.3.1.3): kept declared INVERSE attributes and
    #   invert-created attributes are encoded from the population's
    #   explicit relationships, and the reader reconstructs an omitted
    #   inverted explicit attribute from the encoded inverse values;
    # - ref on attributes and inverses (10.2.19): the accessor QName is
    #   the referenced name (XML attribute for attribute-content,
    #   element otherwise) with the nominal EXPRESS value encoding;
    # - attribute redeclarations occupy their inherited slot
    #   (8.6.2.4).
    #
    # D-04 residuals closed: map="xs:year" uses the explicit Year
    # extension lexical mapping (10.2.13.2); implementation (10.2.21),
    # ref (10.2.19) and containerObject implementation (10.3.7.3)
    # encode values by their nominal EXPRESS type and validate against
    # user-supplied XML Schema documents through P28::Validation.
    module ConfiguredUos
      XSI_NS = "http://www.w3.org/2001/XMLSchema-instance"
      SKIPPED_PARAMETER_VALUES = %i[unset derived].freeze
      ACCESSOR_REPRESENTATIONS = %w[attribute-tag double-tag].freeze
      BOOLEAN_KINDS = %i[boolean logical].freeze
      WHITESPACE_FREE_BASE_KINDS = %i[string binary].freeze

      module_function

      def emit(population, schema, configuration:, id: "uos01",
               schema_ref: nil, target_namespace: nil, prefix: nil,
               configuration_ref: nil)
        Writer.new(
          population, schema, configuration: configuration, id: id,
                              schema_ref: schema_ref, target_namespace: target_namespace,
                              prefix: prefix, configuration_ref: configuration_ref
        ).emit
      end

      def parse(xml, schema, configuration:)
        Reader.new(schema, configuration).parse(xml)
      end

      # Shared directive resolution and model lookups for the
      # configured writer and reader.
      class Base
        def initialize(schema, config)
          @schema = schema
          @config = config
          @slots = Eval::Environment.new(schema: schema)
        end

        private

        # Explicit attribute declarations in clause 7/9 slot order:
        # inherited declarations first, redeclarations occupying their
        # inherited slot (10.3.4/8.6.2.4).
        def closure_attributes(entity)
          @slots.explicit_attribute_entries(entity)
        end

        # 10.3.3.2: a new="true" entity data type exists only in the
        # context schema; its population instances carry the new
        # entity's name as the record keyword and its configured
        # attribute list as the parameter list.
        def new_entity_directives
          @config.new_entity_directives
        end

        def new_entity_directive_for_keyword(keyword)
          return nil unless keyword

          new_entity_directives.find do |directive|
            directive.name &&
              directive.name.safe_downcase == keyword.to_s.safe_downcase
          end
        end

        def new_entity_for_keyword(keyword)
          directive = new_entity_directive_for_keyword(keyword)
          directive && virtual_new_entity(directive)
        end

        def new_entity_base_entity(directive)
          select = directive.select.to_s.split(/\s+/).reject(&:empty?)
          base = select.length == 1 &&
            TypeInfo.find_entity(@schema, select.first)
          unless base
            raise Expressir::UsageError,
                  "entity new=\"true\" name '#{directive.name}' requires " \
                  "a single select entity (10.3.3.2)"
          end

          base
        end

        def virtual_new_entity(directive)
          @virtual_entities ||= {}
          @virtual_entities[directive] ||= begin
            base = new_entity_base_entity(directive)
            attributes = new_entity_attributes(directive, base)
            entity = Model::Declarations::Entity.new(
              id: directive.name,
              attributes: attributes,
              subtype_of: [],
            )
            @virtual_entity_directives ||= {}.compare_by_identity
            @virtual_entity_directives[entity] = directive
            entity
          end
        end

        # 10.3.3.2/10.3.4: "exactly the attributes specified by the
        # attribute directives contained within the entity directive";
        # a new attribute is STRING, a selected one is taken from the
        # base entity's explicit attribute declarations (inherited
        # declarations included).
        def new_entity_attributes(directive, base)
          closure = [base] + Array(base.supertype_closure)
          directive.attributes.filter_map do |attribute_directive|
            if attribute_directive.new
              Model::Declarations::Attribute.new(
                id: attribute_directive.name,
                kind: Model::Declarations::Attribute::EXPLICIT,
                optional: false,
                type: Model::DataTypes::String.new,
              )
            else
              token = attribute_directive.select.to_s.split(".").last
              closure.flat_map { |decl| Array(decl.attributes) }.find do |attr|
                attr.instance_of?(Model::Declarations::Attribute) &&
                  attr.id&.safe_downcase == token&.safe_downcase
              end
            end
          end
        end

        def virtual_entity_directive(entity)
          @virtual_entity_directives&.[](entity)
        end

        def entity_ids_for(entity)
          if (directive = virtual_entity_directive(entity))
            base = new_entity_base_entity(directive)
            return [entity.id, base.id] +
                Array(base.supertype_closure).map(&:id)
          end

          [entity.id] + Array(entity.supertype_closure).map(&:id)
        end

        def entity_xml_name(entity)
          if (directive = virtual_entity_directive(entity))
            return directive.name
          end

          @config.name_for(entity.id, kind: :entity)
        end

        def attribute_xml_name(entity_ids, attribute)
          @config.name_for(
            attribute.id, kind: :attribute, entity_ids: entity_ids,
                          attribute_id: attribute.id
          )
        end

        # 10.2.19: an explicit ref option on the attribute.
        def attribute_ref(entity_ids, attribute)
          @config.ref_for_attribute(
            attribute_id: attribute.id, entity_ids: entity_ids,
          )
        end

        # 10.2.19: the ref replaces the 8.6 accessor mapping; the value
        # itself is encoded by its nominal EXPRESS type (9.4/9.5): the
        # XML attribute form when attribute-content applies, otherwise
        # an element named by the referenced QName (entity values use
        # the double-tag by-reference form, other values attribute-tag).
        def ref_representation(representation, info)
          return "attribute-content" if representation == "attribute-content"

          info.entity? ? "double-tag" : "attribute-tag"
        end

        def attribute_for_slot(entity, index)
          name = Uos.attribute_name(@slots, entity, index)
          return nil unless name

          @slots.attribute_for(entity, name) || Uos.find_attribute_decl(entity, name)
        end

        # Clause 9.4/10.5.1 representation with the 10.5.1 applicability
        # rules (the shared Configuration#applied_exp_attribute).
        def applied_representation(exp_attribute, info)
          @config.applied_exp_attribute(
            exp_attribute,
            entity: info.entity?, simple: info.simple?,
            named: @config.named_type?(info)
          )
        end

        def default_representation(info)
          info.entity? ? "double-tag" : "attribute-tag"
        end

        def representation_for(entity_ids, attribute, info)
          exp_attribute = @config.exp_attribute_for(
            type_kind: info.entity? ? :entity : :other,
            entity_ids: entity_ids, attribute_id: attribute.id
          )
          applied = applied_representation(exp_attribute, info)
          return applied unless applied == "no-tag"
          return applied if no_tag_applicable?(entity_ids, attribute, info)

          default_representation(info)
        end

        # 10.2.5/10.5.1.5: no-tag requires an entity data type without
        # subtypes in the context schema and a non-OPTIONAL attribute;
        # a polymorphic value is an error.
        def no_tag_applicable?(_entity_ids, attribute, info)
          entity = info.entity
          return false unless entity

          if has_subtypes?(entity)
            raise Expressir::UsageError,
                  "exp-attribute=\"no-tag\" on attribute " \
                  "'#{attribute.id}' requires an entity data type " \
                  "without subtypes (10.2.5)"
          end
          if attribute.respond_to?(:optional) && attribute.optional
            return false
          end

          true
        end

        def has_subtypes?(entity)
          @subtype_cache ||= {}
          return @subtype_cache[entity.id] if @subtype_cache.key?(entity.id)

          @subtype_cache[entity.id] =
            Array(@schema.entities).any? do |candidate|
              candidate.id != entity.id &&
                Array(candidate.supertype_closure).any? do |supertype|
                  supertype.id == entity.id
                end
            end
        end

        def effective_content_for(entity_ids, attribute, info)
          raw = @config.content_for(
            entity_ids: entity_ids, attribute_id: attribute.id,
          )
          use_id = @config.use_id_for(
            entity_ids: entity_ids, attribute_id: attribute.id,
          )
          exp_type = if info.entity?
                       @config.exp_type_for_entity([info.entity.id])
                     else
                       @config.exp_type_for_type(info.type_ids)
                     end
          if info.entity?
            effective_content(raw, use_id, exp_type)
          else
            effective_non_entity_content(raw, use_id, exp_type)
          end
        end

        def effective_content(content, use_id, exp_type)
          return "value" if use_id
          return "value" if content == "value"
          return "ref" if content == "ref"
          return "value" if exp_type == "value"

          "ref"
        end

        # 9.4.1: for non-entity values either representation is allowed
        # when unspecified; by-value is chosen here unless content=ref
        # or exp-type=root applies.
        def effective_non_entity_content(content, use_id, exp_type)
          return "value" if use_id
          return "value" if content == "value"
          return "ref" if content == "ref"
          return "value" if exp_type == "value"
          return "ref" if exp_type == "root"

          "value"
        end

        # 8.6.3/9.4.2: attribute-content on a sequence-of-elements
        # aggregate refers to an independent by-value aggregate
        # instance element.
        def aggregate_instance_content?(info)
          info.aggregate? && !tagless_default_or_configured?(info)
        end

        def tagless_default_or_configured?(info)
          default_tagless?(info)
        end

        # 10.3.5/9.3.1.3: an explicit attribute inverted by an inverse
        # directive is by-reference only and honours the inverse keep.
        def inversion_for(entity_ids, attribute)
          Array(entity_ids).each do |entity_id|
            inversion = @config.inversion_for(entity_id, attribute.id)
            return inversion if inversion
          end
          nil
        end

        def inverted_kept?(entity_ids, attribute)
          Array(entity_ids).each do |entity_id|
            inversion = @config.inversion_for(entity_id, attribute.id)
            next unless inversion

            return @config.inverted_attribute_kept?(entity_id, attribute.id)
          end
          true
        end

        # 9.3.1.3/10.3.5: the inverse attributes of the entity data type
        # (declared INVERSE attributes kept by an inverse directive or
        # keep-all, and the new explicit attributes created by invert
        # directives), with their configured accessor representation.
        def inverse_specs_for(entity)
          specs = []
          entity_ids = entity_ids_for(entity)
          inverse_declarations(entity).each do |inverse_attribute|
            declaring = declaring_entity_for(entity, inverse_attribute)
            declaring_id = declaring ? declaring.id : entity.id
            next unless @config.inverse_attribute_kept?(declaring_id,
                                                        inverse_attribute.id)

            directive = @config.inverse_directive_for(
              declaring_id, inverse_attribute.id
            ) || @config.inverse_directive_for(entity.id, inverse_attribute.id)
            specs << declared_inverse_spec(entity, entity_ids,
                                           inverse_attribute, directive)
          end
          @config.invert_directives_for(entity.id).each do |entry|
            specs << inverted_inverse_spec(entity, entity_ids, entry[:inverse])
          end
          specs
        end

        def inverse_declarations(entity)
          ([entity] + Array(entity.supertype_closure)).flat_map do |decl|
            Array(decl.attributes) + Array(decl.inverse_attributes)
          end.select do |attribute|
            attribute.is_a?(Model::Declarations::InverseAttribute) ||
              (attribute.respond_to?(:kind) &&
               attribute.kind == Model::Declarations::Attribute::INVERSE)
          end.uniq { |attribute| attribute.id&.safe_downcase }
        end

        def declaring_entity_for(entity, attribute)
          ([entity] + Array(entity.supertype_closure)).find do |candidate|
            (Array(candidate.attributes) +
              Array(candidate.inverse_attributes)).any? do |attr|
              attr.equal?(attribute) ||
                (attr.respond_to?(:kind) && attribute.respond_to?(:kind) &&
                 attr.kind == attribute.kind &&
                 attr.id&.safe_downcase == attribute.id&.safe_downcase)
            end
          end
        end

        # 9.3.1.3 paragraph 2: a declared INVERSE attribute selected by
        # an inverse directive is converted to an explicit attribute;
        # paragraph 3: a kept INVERSE attribute not affected by an
        # inverse directive is by-reference only.
        def declared_inverse_spec(_entity, entity_ids, inverse_attribute,
                                  directive)
          info = TypeInfo.resolve(@schema, inverse_attribute.type)
          attribute = Model::Declarations::Attribute.new(
            id: directive&.name || inverse_attribute.id,
            kind: Model::Declarations::Attribute::EXPLICIT,
            optional: inverse_attribute.optional != false,
            type: inverse_attribute.type,
          )
          representation = if directive&.exp_attribute
                             applied_representation(directive.exp_attribute,
                                                    info)
                           else
                             representation_for(entity_ids, attribute, info)
                           end
          content = if directive
                      directive.content ||
                        effective_content_for(entity_ids, attribute, info)
                    else
                      "ref"
                    end
          {
            attribute: attribute,
            info: info,
            representation: representation,
            content: content,
            ref: directive&.ref,
            name: attribute_xml_name(entity_ids, attribute),
            entity_ids: entity_ids,
            source: {
              kind: :declared,
              inverse: inverse_attribute,
              owner: inverse_owner_entity(inverse_attribute),
              attribute_id: inverse_paired_attribute_id(inverse_attribute),
            },
          }
        end

        # 10.3.1/10.3.5: invert creates a new explicit attribute on the
        # associated entity whose data type is the owning entity (a SET
        # when maxOccurs is not 1); 9.3.1.3 paragraph 2: the new
        # attribute is represented as an explicit attribute.
        def inverted_inverse_spec(_entity, entity_ids, inverse)
          owner_id, attribute_id = inverse.invert.to_s.split(".", 2)
          owner = TypeInfo.find_entity(@schema, owner_id)
          unless owner && attribute_id
            raise Expressir::UsageError,
                  "inverse invert='#{inverse.invert}' does not name an " \
                  "owning entity attribute (10.3.5)"
          end

          type = Model::References::SimpleReference.new(id: owner.id)
          optional = inverse.min_occurs.to_i.zero?
          type = Model::DataTypes::Set.new(base_type: type) if
            inverse.max_occurs != 1
          attribute = Model::Declarations::Attribute.new(
            id: inverse.name,
            kind: Model::Declarations::Attribute::EXPLICIT,
            optional: optional,
            type: type,
          )
          info = TypeInfo.resolve(@schema, type)
          representation = applied_representation(
            inverse.exp_attribute || "double-tag", info
          )
          content = inverse.content ||
            effective_content_for(entity_ids, attribute, info)
          {
            attribute: attribute,
            info: info,
            representation: representation,
            content: content,
            ref: inverse.ref,
            name: attribute_xml_name(entity_ids, attribute),
            entity_ids: entity_ids,
            source: {
              kind: :invert,
              owner: owner,
              attribute_id: attribute_id,
            },
          }
        end

        # The owning entity of a declared INVERSE attribute: the entity
        # named by its type, or the SELF-qualified entity of the
        # qualified FOR reference.
        def inverse_owner_entity(inverse)
          expr = inverse.expression
          if expr.is_a?(Model::References::AttributeReference)
            ref = expr.ref
            if ref.respond_to?(:entity) && ref.entity.respond_to?(:id)
              qualified = TypeInfo.find_entity(@schema, ref.entity.id)
              return qualified if qualified
            end
          end
          type = inverse.type
          type = type.base_type if type.respond_to?(:base_type) && type.base_type
          name = reference_entity_id(type)
          name && TypeInfo.find_entity(@schema, name)
        end

        def inverse_paired_attribute_id(inverse)
          expr = inverse.expression
          if expr.respond_to?(:attribute) && expr.attribute.respond_to?(:id)
            return expr.attribute.id
          end

          expr.respond_to?(:id) ? expr.id : nil
        end

        def reference_entity_id(reference)
          return reference.id if reference.respond_to?(:id)
          if reference.respond_to?(:base_path) && reference.base_path
            return reference.base_path.to_s.split(".").last
          end

          nil
        end

        # The owning entity role records matching +owner_entity+
        # (including subtypes) in a plain or complex instance.
        def each_owner_role(owner_entity, record)
          if record.is_a?(P21::ComplexRecord)
            record.records.each do |part|
              entity = entity_for_keyword(part.keyword)
              next unless entity && same_or_subtype?(entity, owner_entity)

              yield entity, part
            end
          else
            entity = entity_for_keyword(record.keyword)
            return unless entity && same_or_subtype?(entity, owner_entity)

            yield entity, record
          end
        end

        def same_or_subtype?(entity, owner)
          return true if entity.id&.safe_downcase == owner.id&.safe_downcase

          Array(entity.supertype_closure).any? do |supertype|
            supertype.id&.safe_downcase == owner.id&.safe_downcase
          end
        end

        def tag_source_attribute(entity)
          source = @config.tag_source_for(entity.id)
          return nil unless source

          closure_attributes(entity).find do |attribute|
            attribute.id&.safe_downcase == source.to_s.safe_downcase
          end
        end

        def tag_source_value(entity, record)
          attribute = tag_source_attribute(entity)
          return nil unless attribute

          index = @slots.slots_for(entity)[attribute.id.safe_downcase]
          return nil unless index

          value = record.params[index]
          return nil if SKIPPED_PARAMETER_VALUES.include?(value)

          info = TypeInfo.resolve(@schema, attribute.type)
          map = scalar_map_for(info, entity_ids: [entity.id],
                                     attribute_id: attribute.id)
          encode_scalar_text(value, info, map)
        end

        def encode_scalar_text(value, info, map)
          return Year.encode(value) if map == "xs:year" && info.kind == :integer

          case value
          when P21::Enumeration
            BOOLEAN_KINDS.include?(info.kind) ? Uos.logical_text(value.name) : value.name
          when P21::Binary then encode_binary_text(value.hex, map)
          else
            if info.kind == :binary && value.is_a?(String)
              encode_binary_text(value, map)
            elsif BOOLEAN_KINDS.include?(info.kind) && value.is_a?(String)
              Uos.logical_text(value)
            else
              value.to_s
            end
          end
        end

        def encode_binary_text(hex, map)
          return hex unless map == "xs:base64Binary"

          Base64.strict_encode64([hex].pack("H*"))
        end

        def tag_value_for(entity, record)
          values = @config.tag_values_for(entity.id)
          return nil unless values && !values.empty?

          source = tag_source_value(entity, record)
          return nil unless source && values.include?(source)

          source
        end

        def decode_scalar(text, info, map)
          case info.kind
          when :boolean
            P21::Enumeration.new(Uos.logical_item(text, %w[T F]))
          when :logical
            P21::Enumeration.new(Uos.logical_item(text, %w[T F UNKNOWN]))
          when :enumeration
            P21::Enumeration.new(text)
          when :binary
            P21::Binary.new(decode_binary_text(text, map))
          when :integer
            map == "xs:year" ? Year.decode(text) : Uos.numeric(text)
          when :real, :number
            Uos.numeric(text)
          else
            text
          end
        end

        def decode_binary_text(text, map)
          return text unless map == "xs:base64Binary"

          Base64.strict_decode64(text).unpack1("H*").upcase
        end

        def aggregate_tagless?(entity_ids, attribute_id, info,
                               aggregate_depth: 0)
          @config.tagless_for(
            type_ids: info.type_ids, entity_ids: entity_ids,
            attribute_id: attribute_id,
            aggregate_depth: aggregate_depth,
            default: default_tagless?(info, aggregate_depth: aggregate_depth)
          )
        end

        def default_tagless_for_base?(base, map = nil)
          return false unless base
          return default_tagless_for_base?(base.base, map) if base.aggregate?
          return false if base.entity?
          return true if base.enumeration?

          if base.simple?
            if WHITESPACE_FREE_BASE_KINDS.include?(base.kind)
              base_map = map || @config.map_for(type_ids: base.type_ids)
              return !base_map.nil? && @config.whitespace_free_map?(base_map)
            end
            return true
          end
          false
        end

        def use_id_for(entity_ids, attribute)
          @config.use_id_for(
            entity_ids: entity_ids, attribute_id: attribute.id,
          )
        end

        def scalar_map_for(info, entity_ids: [], attribute_id: nil)
          return nil unless info.simple? && info.map_fundamental

          if attribute_id
            explicit = @config.explicit_attribute_map(
              attribute_id: attribute_id, entity_ids: entity_ids,
            )
            return explicit if explicit
          end
          @config.map_for(type_ids: info.type_ids)
        end

        def default_tagless?(info, aggregate_depth: 0)
          base = info.base
          return default_tagless_for_base?(base) if aggregate_depth.positive?
          return false unless base
          return false if base.entity?
          return true if base.enumeration?

          if base.simple?
            if WHITESPACE_FREE_BASE_KINDS.include?(base.kind)
              base_map = @config.map_for(type_ids: base.type_ids)
              return !base_map.nil? && @config.whitespace_free_map?(base_map)
            end
            return true
          end
          false
        end

        def tagless_for(entity_ids, attribute_id, info)
          @config.tagless_for(
            type_ids: info.type_ids, entity_ids: entity_ids,
            attribute_id: attribute_id, default: default_tagless?(info)
          )
        end

        def entity_for_keyword(keyword)
          TypeInfo.find_entity(@schema, keyword)
        end

        def array_of_array?(info)
          return false unless info.aggregate? && info.base&.aggregate?

          aggregate_kind(info.aggregate) == :array &&
            aggregate_kind(info.base.aggregate) == :array
        end

        def aggregate_kind(aggregate)
          case aggregate
          when Model::DataTypes::Array then :array
          when Model::DataTypes::List then :list
          when Model::DataTypes::Set then :set
          when Model::DataTypes::Bag then :bag
          end
        end

        def deepest_base_info(info)
          return info unless info.aggregate?

          deepest_base_info(info.base)
        end

        def component_content_for(entity_ids, attribute, info)
          explicit = @config.aggregate_content_for(
            attribute_id: attribute.id, entity_ids: entity_ids,
          )
          return explicit if explicit

          base = deepest_base_info(info)
          if base.entity?
            effective_content_for(entity_ids, attribute, base)
          else
            raw = @config.content_for(
              entity_ids: entity_ids, attribute_id: attribute.id,
            )
            exp_type = @config.exp_type_for_type(base.type_ids)
            effective_non_entity_content(raw, false, exp_type)
          end
        end
      end

      # Population -> configured clause 9 instance XML.
      class Writer < Base
        def initialize(population, schema, configuration:, id:,
                       schema_ref: nil, target_namespace: nil, prefix: nil,
                       configuration_ref: nil)
          super(schema, configuration)
          @population = population
          @id = id
          @schema_ref = schema_ref
          @target_namespace =
            target_namespace || configuration.target_namespace ||
            P28.default_target_namespace(schema.id)
          @prefix = prefix || Uos.default_prefix(schema)
          @configuration_ref = configuration_ref
          @nested_pids = {}
          @nested_emitted = {}
          @no_tag_pids = {}
          @extra_instances = []
          @value_id_counter = nil
        end

        def emit
          compute_nested_pids
          ctx = Moxml::Context.new
          @doc = ctx.create_document
          uos = @doc.create_element("#{@prefix}:uos")
          attributes = {
            "id" => @id,
            "express" => @schema.id,
            "xmlns:#{@prefix}" => @target_namespace,
            "xmlns:exp" => COMMON_NS,
            "xmlns:xsi" => XSI_NS,
          }
          @config.schema_namespaces.each do |directive|
            next unless directive.prefix && !directive.prefix.empty? &&
              directive.uri

            attributes["xmlns:#{directive.prefix}"] ||= directive.uri
          end
          attributes["schema"] = @schema_ref if @schema_ref
          attributes["configuration"] = @configuration_ref if
            @configuration_ref
          uos.set_attributes(attributes)
          @doc.add_child(uos)
          @population.instances.each do |pid, record|
            next if @nested_pids[pid]

            uos.add_child(instance_element(pid, record))
          end
          @extra_instances.each { |node| uos.add_child(node) }
          @doc.to_xml
        end

        private

        # 9.4.1/10.2.2: instances whose attribute position encodes
        # content="value" (or exp-type="value"/use-id="true") are
        # represented by value inside the owning instance element and
        # are not repeated as independent instances (9.3.1). 9.4.6:
        # no-tag associated instances are represented inline.
        def compute_nested_pids
          queue = @population.instances.keys.dup
          visited = {}
          while (pid = queue.shift)
            next if visited[pid]

            visited[pid] = true
            record = @population.instances[pid]
            next unless record

            each_entity_record(record) do |entity, part|
              entity_ids = entity_ids_for(entity)
              part.params.each_with_index do |value, index|
                attribute = attribute_for_slot(entity, index)
                next unless attribute

                info = TypeInfo.resolve(@schema, attribute.type)
                if info.entity?
                  next unless value.is_a?(String) && value.start_with?("#")

                  representation = representation_for(entity_ids, attribute,
                                                      info)
                  if representation == "no-tag"
                    register_no_tag_target!(value, attribute)
                    next
                  end
                  next if representation == "attribute-content"
                  next unless effective_content_for(entity_ids, attribute,
                                                    info) == "value"

                  target = @population.instances[value]
                  next unless target

                  @nested_pids[value] = true
                  queue << value
                elsif info.aggregate?
                  next unless component_content_for(
                    entity_ids, attribute, info
                  ) == "value"

                  entity_refs_for(info, value).each do |ref_pid|
                    target = @population.instances[ref_pid]
                    next unless target

                    @nested_pids[ref_pid] = true
                    queue << ref_pid
                  end
                end
              end
              mark_nested_inverse_pids(entity, pid, queue)
            end
          end
        end

        # 9.3.1.3: a single-valued inverse-created/declared inverse
        # attribute encoded content="value" nests its owning entity
        # instance by value. Aggregate inverse values keep by-reference
        # components (9.4.1).
        def mark_nested_inverse_pids(entity, pid, queue)
          inverse_specs_for(entity).each do |spec|
            next unless spec[:info].entity?
            next if spec[:representation] == "attribute-content"
            next unless spec[:content] == "value"

            value = inverse_value(pid, spec)
            next unless value.is_a?(String) && value.start_with?("#")
            next unless @population.instances[value]

            @nested_pids[value] = true
            queue << value
          end
        end

        # 9.4.6: a no-tag associated instance is inlined into the owning
        # element; one associated instance may carry exactly one
        # attribute occurrence (the inline encoding has no identity).
        def register_no_tag_target!(pid, attribute)
          if @no_tag_pids[pid] || reference_count(pid) > 1
            raise Expressir::UsageError,
                  "no-tag attribute '#{attribute.id}' references an " \
                  "instance represented more than once (10.2.5)"
          end
          unless @population.instances[pid]
            raise Expressir::Error,
                  "reference '#{pid}' has no instance in the population"
          end

          @no_tag_pids[pid] = true
          @nested_pids[pid] = true
        end

        def reference_count(pid)
          count = 0
          stack = @population.instances.values.dup
          until stack.empty?
            record = stack.pop
            params = if record.is_a?(P21::ComplexRecord)
                       record.records.flat_map(&:params)
                     else
                       record.params
                     end
            params.each do |value|
              if value.is_a?(Array)
                stack.push(P21::Record.new("", value))
              elsif value.is_a?(String) && value == pid
                count += 1
              end
            end
          end
          count
        end

        def each_entity_record(record, &)
          if record.is_a?(P21::ComplexRecord)
            record.records.each do |part|
              entity = entity_for_keyword(part.keyword)
              yield(entity, part) if entity
            end
          else
            entity = entity_for_keyword(record.keyword) ||
              new_entity_for_keyword(record.keyword)
            yield(entity, record) if entity
          end
        end

        def instance_element(pid, record)
          if record.is_a?(P21::ComplexRecord)
            synthetic_element(pid, record) || complex_entity_element(pid, record)
          else
            entity = entity_for_keyword(record.keyword) ||
              new_entity_for_keyword(record.keyword)
            unless entity
              raise Expressir::Error,
                    "no entity matches Part 21 keyword '#{record.keyword}'"
            end

            entity_record_element(entity, record, id: Uos.instance_id(pid),
                                                  pid: pid)
          end
        end

        # 10.3.3.1/8.5.4.5: an uncharacterized complex entity instance
        # whose instantiated entity set matches a synthetic entity
        # directive is represented as an instance of the synthetic type.
        def synthetic_element(pid, record)
          directive = synthetic_directive_for(record)
          return nil unless directive

          node = @doc.create_element(
            "#{@prefix}:#{synthetic_entity_name(directive)}",
          )
          node.set_attributes("id" => Uos.instance_id(pid))
          seen = {}
          record.records.each do |part|
            entity = entity_for_keyword(part.keyword)
            next unless entity

            entity_ids = entity_ids_for(entity)
            part.params.each_with_index do |value, index|
              next if SKIPPED_PARAMETER_VALUES.include?(value)

              attribute = attribute_for_slot(entity, index)
              next unless attribute

              key = attribute.id&.safe_downcase
              next if key && seen[key]

              seen[key] = true if key
              encode_single_attribute(entity_ids, attribute, value, node)
            end
          end
          node
        end

        def synthetic_directive_for(record)
          keywords = record.records.map { |part| part.keyword.to_s.upcase }
          @config.synthetic_directives.find do |directive|
            names = directive.synthetic.to_s.split(/\s+/).reject(&:empty?)
            names.map(&:upcase).sort == keywords.sort
          end
        end

        def synthetic_entity_name(directive)
          return directive.name if directive.name

          directive.synthetic.to_s.split(/\s+/).reject(&:empty?)
            .map { |id| @config.xml_name(id) }.join("-")
        end

        # 9.3.4: one by-value child per supertype component; the id
        # rides the complexEntity element.
        def complex_entity_element(pid, record)
          node = @doc.create_element("exp:complexEntity")
          node.set_attributes("id" => Uos.instance_id(pid))
          record.records.each do |part|
            entity = entity_for_keyword(part.keyword)
            unless entity
              raise Expressir::Error,
                    "no entity matches Part 21 keyword '#{part.keyword}'"
            end

            node.add_child(
              entity_record_element(entity, part, id: nil, pid: pid),
            )
          end
          node
        end

        def entity_record_element(entity, record, id: nil, pid: nil)
          tag_value = tag_value_for(entity, record)
          name = tag_value || entity_xml_name(entity)
          node = @doc.create_element("#{@prefix}:#{name}")
          node.set_attributes("id" => id) if id
          encode_entity_attributes(
            entity, record, node,
            omit_accessor: tag_value ? tag_source_attribute(entity) : nil,
            pid: pid
          )
          node
        end

        def encode_entity_attributes(entity, record, node,
                                     omit_accessor: nil, pid: nil)
          entity_ids = entity_ids_for(entity)
          text_content = nil
          record.params.each_with_index do |value, index|
            next if SKIPPED_PARAMETER_VALUES.include?(value)

            attribute = attribute_for_slot(entity, index)
            next unless attribute
            next if omit_accessor && attribute.id == omit_accessor.id

            text = encode_single_attribute(entity_ids, attribute, value, node)
            text_content = text unless text.nil?
          end
          encode_inverse_attributes(entity, pid, node) if pid
          node.content = text_content unless text_content.nil?
        end

        # 9.3.1.3: the values of kept INVERSE attributes and of the new
        # explicit attributes created by invert directives are derived
        # from the explicit relationships of the Part 21 population.
        def encode_inverse_attributes(entity, pid, node)
          inverse_specs_for(entity).each do |spec|
            value = inverse_value(pid, spec)
            next if value.nil?

            encode_inverse_spec_value(spec, value, node)
          end
        end

        def encode_inverse_spec_value(spec, value, node)
          encode_attribute_representation(
            spec[:entity_ids], spec[:attribute], spec[:info], value, node,
            spec[:representation], spec[:content], ref: spec[:ref]
          )
        end

        def inverse_value(pid, spec)
          source = spec[:source]
          owner = source[:owner]
          attribute_id = source[:attribute_id]
          return nil unless owner && attribute_id

          aggregate = spec[:info].aggregate?
          kind = aggregate ? aggregate_kind(spec[:info].aggregate) : nil
          refs = owner_references_to(pid, owner, attribute_id, kind)
          aggregate ? refs : refs.first
        end

        def owner_references_to(pid, owner_entity, attribute_id, kind)
          refs = []
          seen = {}
          @population.instances.each do |owner_pid, record|
            occurrences = 0
            each_owner_role(owner_entity, record) do |entity, part|
              slot = @slots.slots_for(entity)[attribute_id.safe_downcase]
              next unless slot

              value = part.params[slot]
              next if SKIPPED_PARAMETER_VALUES.include?(value)

              occurrences += reference_occurrences(value, pid)
            end
            next if occurrences.zero?

            if kind.nil? || kind == :set
              next if seen[owner_pid]

              seen[owner_pid] = true
              refs << owner_pid
            else
              occurrences.times { refs << owner_pid }
            end
          end
          refs.sort_by { |ref| ref.to_s.delete_prefix("#").to_i }
        end

        def reference_occurrences(value, pid)
          case value
          when String then value == pid ? 1 : 0
          when Array then value.sum { |item| reference_occurrences(item, pid) }
          when P21::TypedValue
            reference_occurrences(value.value, pid)
          else 0
          end
        end

        def encode_single_attribute(entity_ids, attribute, value, node)
          return nil unless @config.attribute_kept?(
            attribute_id: attribute.id, entity_ids: entity_ids,
          )
          return nil unless inverted_kept?(entity_ids, attribute)

          info = TypeInfo.resolve(@schema, attribute.type)
          if representation_for(entity_ids, attribute, info) == "no-tag"
            encode_no_tag(entity_ids, attribute, info, value, node)
            return nil
          end

          if inversion_for(entity_ids, attribute) &&
              empty_inverted_value?(value, info)
            return nil
          end

          encode_attribute(entity_ids, attribute, info, value, node)
        end

        # 9.3.1.3: an inverted attribute whose set is empty is omitted
        # altogether (no empty accessor and no nil value).
        def empty_inverted_value?(value, info)
          return value.nil? unless info.aggregate?

          Array(value).empty?
        end

        # 9.4.6: the associated entity's attributes are encoded as if
        # they were attributes of the owning entity.
        def encode_no_tag(_entity_ids, attribute, info, value, node)
          target_pid = reference_pid!(value, attribute)
          record = @population.instances[target_pid]
          unless record
            raise Expressir::Error,
                  "reference '#{target_pid}' has no instance in the population"
          end
          if record.is_a?(P21::ComplexRecord)
            raise Expressir::UsageError,
                  "no-tag on a complex entity instance is outside the " \
                  "configured binding (10.2.5)"
          end

          actual = entity_for_keyword(record.keyword) || info.entity
          encode_entity_attributes(actual, record, node)
        end

        def encode_attribute(entity_ids, attribute, info, value, node)
          representation = representation_for(entity_ids, attribute, info)
          content = effective_content_for(entity_ids, attribute, info)
          if inversion_for(entity_ids, attribute)
            content = "ref"
          end
          encode_attribute_representation(entity_ids, attribute, info, value,
                                          node, representation, content)
        end

        def encode_attribute_representation(entity_ids, attribute, info, value,
                                            node, representation, content,
                                            ref: nil)
          if value.is_a?(P21::TypedValue)
            raise Expressir::Error,
                  "typed parameter values are outside the v1 configured " \
                  "binding (TODO.p28/05 boundary)"
          end

          scalar_map = scalar_map_for(
            info, entity_ids: entity_ids, attribute_id: attribute.id
          )
          ref ||= attribute_ref(entity_ids, attribute)
          if ref
            return encode_ref_value(
              entity_ids, attribute, info, value, node, ref,
              ref_representation(representation, info), content, scalar_map
            )
          end

          case representation
          when "attribute-content"
            encode_attribute_content(
              entity_ids, attribute, info, value, node, scalar_map, content
            )
            nil
          when "double-tag"
            node.add_child(
              double_tag_element(entity_ids, attribute, info, value, content,
                                 scalar_map),
            )
            nil
          when "type-tag"
            encode_type_tag(entity_ids, attribute, info, value, node, content,
                            scalar_map)
            nil
          when "no-tag-simple"
            encode_scalar(value, info, scalar_map)
          else
            node.add_child(
              attribute_tag_element(entity_ids, attribute, info, value,
                                    content, scalar_map),
            )
            nil
          end
        end

        # rubocop:disable-next Metrics/ParameterLists
        def encode_ref_value(entity_ids, attribute, info, value, node, ref,
                             representation, content, scalar_map)
          if representation == "attribute-content"
            node.set_attributes(
              ref => attribute_content_text(entity_ids, attribute, info, value,
                                            scalar_map, content),
            )
            return nil
          end

          element =
            if representation == "double-tag"
              double_tag_element(entity_ids, attribute, info, value, content,
                                 scalar_map, name: ref)
            else
              attribute_tag_element(entity_ids, attribute, info, value,
                                    content, scalar_map, name: ref)
            end
          node.add_child(element)
          nil
        end

        def encode_attribute_content(entity_ids, attribute, info, value, node,
                                     scalar_map, content)
          name = attribute_xml_name(entity_ids, attribute)
          text = attribute_content_text(entity_ids, attribute, info, value,
                                        scalar_map, content)
          node.set_attributes(name => text)
        end

        def attribute_content_text(entity_ids, attribute, info, value,
                                   scalar_map, content)
          if info.entity?
            target_pid = reference_pid!(value, attribute)
            Uos.instance_id(target_pid)
          elsif info.aggregate? && tagless_at?(entity_ids, attribute, info, 0) &&
              content != "ref"
            encode_inline_aggregate(entity_ids, attribute, info, value,
                                    scalar_map)
          elsif info.aggregate? || content == "ref"
            register_value_instance(
              entity_ids, attribute, info, value, scalar_map
            )
          else
            encode_scalar(value, info, scalar_map)
          end
        end

        # 8.4.2/9.4.2: an accessor attribute can carry a list-of-values
        # aggregate as whitespace text; sequence-of-elements and
        # by-reference aggregates use a by-value instance element id.
        def encode_inline_aggregate(_entity_ids, attribute, info, value,
                                    _scalar_map)
          values = Array(value)
          base = info.base
          if base.entity?
            values.map do |item|
              Uos.instance_id(reference_pid!(item, attribute))
            end.join(" ")
          else
            base_map = scalar_map_for(base)
            values.map { |item| encode_scalar(item, base, base_map) }.join(" ")
          end
        end

        def attribute_tag_element(entity_ids, attribute, info, value, content,
                                  scalar_map, name: nil)
          name ||= attribute_xml_name(entity_ids, attribute)
          node = @doc.create_element(name)
          if info.entity?
            if content == "value"
              encode_attribute_tag_value(entity_ids, attribute, info, value,
                                         node)
            else
              target_pid = reference_pid!(value, attribute)
              node.set_attributes(
                "ref" => Uos.instance_id(target_pid),
                "xsi:nil" => "true",
              )
            end
          elsif content == "ref"
            value_id = register_value_instance(
              entity_ids, attribute, info, value, scalar_map
            )
            node.set_attributes("ref" => value_id, "xsi:nil" => "true")
          elsif info.aggregate?
            encode_aggregate_value(entity_ids, attribute, info, value, node,
                                   scalar_map)
          else
            node.content = encode_scalar(value, info, scalar_map)
          end
          node
        end

        # 9.4.3.4: the accessor element itself carries the associated
        # entity's attributes (no id; xsi:type on subtype values).
        def encode_attribute_tag_value(_entity_ids, attribute, info, value,
                                       node)
          target_pid = reference_pid!(value, attribute)
          record = @population.instances[target_pid]
          unless record
            raise Expressir::Error,
                  "reference '#{target_pid}' has no instance in the population"
          end

          actual = entity_for_keyword(record.keyword)
          unless actual
            raise Expressir::Error,
                  "no entity matches Part 21 keyword '#{record.keyword}'"
          end
          if actual.id != info.entity.id
            node.set_attributes(
              "xsi:type" => "#{@prefix}:#{entity_xml_name(actual)}",
            )
          end
          encode_entity_attributes(actual, record, node, pid: target_pid)
        end

        def double_tag_element(entity_ids, attribute, info, value, content,
                               scalar_map, name: nil)
          name ||= attribute_xml_name(entity_ids, attribute)
          node = @doc.create_element(name)
          use_id = use_id_for(entity_ids, attribute)
          if info.entity?
            node.add_child(
              entity_value_element(info.entity, value, nested: content == "value",
                                                       use_id: use_id),
            )
          elsif info.aggregate? || content == "ref"
            node.add_child(
              value_instance_child(
                entity_ids, attribute, info, value, content, scalar_map
              ),
            )
          else
            node.add_child(simple_instance_element(value, info, scalar_map))
          end
          node
        end

        # 9.4.4/9.10: the single instance element inside a double-tag
        # accessor, by-value or by-reference.
        def value_instance_child(entity_ids, attribute, info, value, content,
                                 scalar_map)
          if content == "ref"
            value_id = register_value_instance(
              entity_ids, attribute, info, value, scalar_map
            )
            node = @doc.create_element(
              value_instance_element_name(info, scalar_map),
            )
            node.set_attributes("ref" => value_id, "xsi:nil" => "true")
            node
          else
            value_instance_element(
              entity_ids, attribute, info, value, scalar_map
            )
          end
        end

        def encode_type_tag(entity_ids, attribute, info, value, node, content,
                            scalar_map)
          if info.entity?
            node.add_child(
              entity_value_element(
                info.entity, value,
                nested: content == "value",
                use_id: use_id_for(entity_ids, attribute)
              ),
            )
          elsif info.aggregate?
            # 9.4.5: one instance element per component value; an
            # unspecified content falls back to the component default.
            base = info.base
            explicit = @config.content_for(
              entity_ids: entity_ids, attribute_id: attribute.id,
            )
            comp_content = explicit || component_content_for(
              entity_ids, attribute, info
            )
            Array(value).each do |item|
              node.add_child(
                component_element(entity_ids, attribute, info, base, item,
                                  comp_content, use_id: false, depth: 0),
              )
            end
          else
            node.add_child(
              value_instance_or_reference(
                entity_ids, attribute, info, value, content, scalar_map
              ),
            )
          end
        end

        # 8.6.5/9.4.5: the instance element for a named non-entity data
        # type, by-value (9.10.1) or by-reference (9.10.2).
        def value_instance_or_reference(entity_ids, attribute, info, value,
                                        content, scalar_map)
          if content == "ref"
            value_id = register_value_instance(
              entity_ids, attribute, info, value, scalar_map
            )
            node = @doc.create_element(
              value_instance_element_name(info, scalar_map),
            )
            node.set_attributes("ref" => value_id, "xsi:nil" => "true")
            node
          else
            value_instance_element(
              entity_ids, attribute, info, value, scalar_map
            )
          end
        end

        # 9.3.1/9.3.3: a by-value entity instance element (nested or
        # independent) or a by-reference instance element (ref +
        # xsi:nil="true"). Nested by-value elements carry the id only
        # when use-id="true" (9.3.1).
        def entity_value_element(declared_entity, value, nested:, use_id:)
          target_pid = reference_pid!(value, nil)
          record = @population.instances[target_pid]
          actual = record ? entity_for_keyword(record.keyword) : nil
          actual ||= declared_entity
          tag_value = if record && !record.is_a?(P21::ComplexRecord)
                        tag_value_for(actual, record)
                      end
          name = tag_value || entity_xml_name(actual)
          element_name = "#{@prefix}:#{name}"
          if nested && record
            if use_id && @nested_emitted[target_pid]
              return reference_instance_element(element_name, target_pid)
            end

            @nested_emitted[target_pid] = true
            node = @doc.create_element(element_name)
            node.set_attributes("id" => Uos.instance_id(target_pid)) if use_id
            if record.is_a?(P21::ComplexRecord)
              record.records.each do |part|
                part_entity = entity_for_keyword(part.keyword)
                next unless part_entity

                encode_entity_attributes(part_entity, part, node, pid: target_pid)
              end
            else
              encode_entity_attributes(
                actual, record, node,
                omit_accessor: tag_value ? tag_source_attribute(actual) : nil,
                pid: target_pid
              )
            end
            node
          else
            reference_instance_element(element_name, target_pid)
          end
        end

        def reference_instance_element(element_name, target_pid)
          node = @doc.create_element(element_name)
          node.set_attributes(
            "ref" => Uos.instance_id(target_pid), "xsi:nil" => "true",
          )
          node
        end

        # 9.8: encode an aggregate value into +node+ honoring tagless,
        # nested flatten/rows, aggregate directives and component content.
        def encode_aggregate_value(entity_ids, attribute, info, value, node,
                                   scalar_map, depth: 0)
          base = info.base
          unless base
            raise Expressir::Error,
                  "unresolved aggregate base type for '#{attribute.id}'"
          end
          if base.aggregate?
            encode_nested_aggregate(entity_ids, attribute, info, value, node,
                                    scalar_map, depth: depth)
            return node
          end

          if tagless_at?(entity_ids, attribute, info, depth)
            encode_tagless_aggregate(node, base, Array(value), scalar_map)
          else
            content = component_content_for(entity_ids, attribute, info)
            use_id = aggregate_use_id_at?(entity_ids, attribute, info, depth)
            Array(value).each do |item|
              node.add_child(
                component_element(entity_ids, attribute, info, base, item,
                                  content, use_id: use_id, depth: depth),
              )
            end
          end
          node
        end

        def tagless_at?(entity_ids, attribute, info, depth)
          aggregate_tagless?(entity_ids, attribute.id, info,
                             aggregate_depth: depth)
        end

        def aggregate_use_id_at?(entity_ids, attribute, _info, depth)
          @config.aggregate_use_id?(
            attribute_id: attribute.id, entity_ids: entity_ids, depth: depth,
          )
        end

        # 9.8.5: nested aggregate values (flatten true -> serialized
        # array; false -> sequence of rows).
        def encode_nested_aggregate(entity_ids, attribute, info, value, node,
                                    scalar_map, depth:)
          flatten = @config.flatten_for(
            type_ids: info.type_ids, entity_ids: entity_ids,
            attribute_id: attribute.id, aggregate_depth: depth
          )
          if flatten || array_of_array?(info)
            encode_serialized_array(entity_ids, attribute, info, value, node,
                                    scalar_map, depth: depth)
          else
            encode_sequence_of_rows(entity_ids, attribute, info, value, node,
                                    scalar_map, depth: depth)
          end
          node
        end

        # 9.8.5.4: serialized array - deepest values in order with
        # arraySize dimensions (tagless deepest values as LIST text).
        # 10.2.9/9.8.5.4: the serialized-array form requires equal LIST
        # row sizes; a non-rectangular (ragged) value uses the 9.8.5.3
        # multi-dimensional ARRAY representation (maximum arraySize
        # dimensions plus pos indices on each deepest-value element).
        def encode_serialized_array(entity_ids, attribute, info, value, node,
                                    _scalar_map, depth:)
          dims = value_dimensions(value, info)
          node.set_attributes("arraySize" => dims.join(" ")) unless dims.empty?
          unless rectangular_aggregate?(value, info)
            encode_ragged_serialized_array(entity_ids, attribute, info, value,
                                           node, depth: depth)
            return
          end

          base_info = deepest_base_info(info)
          content = component_content_for(entity_ids, attribute, info)
          leaves = flatten_leaf_values(value, info)
          if base_info.entity? || content == "ref" ||
              !tagless_at?(entity_ids, attribute, info, depth)
            use_id = aggregate_use_id_at?(entity_ids, attribute, info, depth)
            leaves.each do |item|
              node.add_child(
                component_element(entity_ids, attribute, info, base_info, item,
                                  content, use_id: use_id, depth: depth),
              )
            end
          else
            base_map = scalar_map_for(base_info)
            node.content = leaves.map do |item|
              encode_scalar(item, base_info, base_map)
            end.join(" ")
          end
        end

        def encode_ragged_serialized_array(entity_ids, attribute, info, value,
                                           node, depth:)
          base_info = deepest_base_info(info)
          content = component_content_for(entity_ids, attribute, info)
          use_id = aggregate_use_id_at?(entity_ids, attribute, info, depth)
          aggregate_leaf_entries(value, info) do |positions, item|
            child = component_element(entity_ids, attribute, info, base_info,
                                      item, content, use_id: use_id,
                                                     depth: depth)
            child.set_attributes("pos" => positions.join(" "))
            node.add_child(child)
          end
        end

        def rectangular_aggregate?(value, info)
          return true unless info.aggregate? && info.base&.aggregate?

          rows = Array(value)
          lengths = rows.map { |row| row.is_a?(Array) ? row.length : 1 }
          return false unless lengths.uniq.length <= 1

          rows.all? do |row|
            row.is_a?(Array) ? rectangular_aggregate?(row, info.base) : true
          end
        end

        # 9.8.5.3: pos sequences for each deepest value; ARRAY positions
        # are zero-based (7.2.2.4 example), LIST positions begin with 1.
        def aggregate_leaf_entries(value, info, positions = [], &block)
          return yield(positions, value) unless info.aggregate?

          values = Array(value)
          offset = aggregate_kind(info.aggregate) == :array ? 0 : 1
          values.each_with_index do |item, index|
            aggregate_leaf_entries(item, info.base,
                                   positions + [offset + index], &block)
          end
        end

        def value_dimensions(value, info)
          return [] unless info.aggregate?

          values = Array(value)
          base = info.base
          return [values.length] unless base.aggregate?

          inner = values.map { |item| value_dimensions(item, base) }
          depth = inner.map(&:length).max || 0
          nested = (0...depth).map do |index|
            inner.map { |dims| dims[index] || 0 }.max || 0
          end
          [values.length, *nested]
        end

        def flatten_leaf_values(value, info)
          return [value] unless info.aggregate?

          Array(value).flat_map { |item| flatten_leaf_values(item, info.base) }
        end

        # 9.8.5.1: sequence of rows - each row is an instance element
        # for the nested aggregate data type.
        def encode_sequence_of_rows(entity_ids, attribute, info, value, node,
                                    scalar_map, depth:)
          inner = info.base
          custom = @config.aggregate_name_for(
            attribute_id: attribute.id, entity_ids: entity_ids, depth: depth,
          )
          Array(value).each do |row|
            row_node = @doc.create_element(
              custom ? "#{@prefix}:#{custom}" : value_instance_element_name(inner, nil),
            )
            encode_aggregate_value(entity_ids, attribute, inner, row, row_node,
                                   scalar_map, depth: depth + 1)
            node.add_child(row_node)
          end
        end

        # 9.8.1/9.8.4: whitespace-separated values or IDREFs.
        def encode_tagless_aggregate(node, base, values, _scalar_map)
          if base.entity?
            node.content = values.map do |item|
              Uos.instance_id(reference_pid!(item, nil))
            end.join(" ")
          else
            base_map = scalar_map_for(base)
            node.content = values.map do |item|
              encode_scalar(item, base, base_map)
            end.join(" ")
          end
          node
        end

        # 9.8.2/9.8.7: one instance element per component value.
        def component_element(entity_ids, attribute, _info, base, value,
                              content, use_id:, depth:)
          if base.entity?
            target_pid = reference_pid!(value, nil)
            record = @population.instances[target_pid]
            actual = record ? entity_for_keyword(record.keyword) : nil
            actual ||= base.entity
            if content == "value" && record
              if use_id && @nested_emitted[target_pid]
                return reference_instance_element(
                  "#{@prefix}:#{entity_xml_name(actual)}", target_pid
                )
              end
              @nested_emitted[target_pid] = true
              node = @doc.create_element(
                "#{@prefix}:#{entity_xml_name(actual)}",
              )
              node.set_attributes("id" => Uos.instance_id(target_pid)) if
                use_id
              encode_entity_attributes(actual, record, node, pid: target_pid)
              node
            else
              reference_instance_element(
                "#{@prefix}:#{entity_xml_name(actual)}", target_pid
              )
            end
          elsif base.aggregate?
            node = @doc.create_element(
              value_instance_element_name(base, nil),
            )
            encode_aggregate_value(entity_ids, attribute, base, value, node,
                                   scalar_map_for(base), depth: depth + 1)
            node
          elsif content == "ref"
            value_id = register_value_instance(
              entity_ids, attribute, base, value, scalar_map_for(base),
              component: true
            )
            node = @doc.create_element(
              value_instance_element_name(base, scalar_map_for(base)),
            )
            node.set_attributes("ref" => value_id, "xsi:nil" => "true")
            node
          else
            simple_instance_element(
              value, base, scalar_map_for(base)
            )
          end
        end

        # 7.4.1/7.4.3: the instance element for a simple/defined value:
        # Base XML Schema exp:*-wrapper for primitives, the defined
        # type's wrapper instance element in the target namespace.
        def simple_instance_element(value, info, scalar_map)
          node = @doc.create_element(
            value_instance_element_name(info, scalar_map),
          )
          node.content = encode_scalar(value, info, scalar_map)
          node
        end

        def value_instance_element(entity_ids, attribute, info, value,
                                   scalar_map)
          node = @doc.create_element(
            value_instance_element_name(info, scalar_map),
          )
          if info.aggregate?
            if tagless_at?(entity_ids, attribute, info, 0)
              info.base
              node.content = encode_inline_aggregate(
                entity_ids, attribute, info, value, scalar_map
              )
            else
              encode_aggregate_value(entity_ids, attribute, info, value, node,
                                     scalar_map)
            end
          else
            node.content = encode_scalar(value, info, scalar_map)
          end
          node
        end

        def register_value_instance(entity_ids, attribute, info, value,
                                    scalar_map, component: false)
          node = value_instance_element(
            entity_ids, attribute, info, value, scalar_map
          )
          id = next_value_id
          node.set_attributes("id" => id)
          @extra_instances << node
          id
        end

        def value_instance_element_name(info, scalar_map)
          if info.aggregate?
            if info.defined_type
              "#{@prefix}:#{TypeInfo.instance_element_name(info, @config)}"
            else
              "#{@prefix}:#{TypeInfo.aggregate_instance_element_name(info, @config, map: scalar_map)}"
            end
          else
            name = TypeInfo.instance_element_name(info, @config,
                                                  map: scalar_map)
            if info.defined_type
              "#{@prefix}:#{name}"
            else
              "exp:#{name}"
            end
          end
        end

        def next_value_id
          if @value_id_counter.nil?
            max = @population.instances.keys.map do |pid|
              pid.to_s.delete_prefix("#").to_i
            end.max || 0
            @value_id_counter = max
          end
          @value_id_counter += 1
          "id#{@value_id_counter}"
        end

        def entity_refs_for(info, value)
          if info.entity?
            value.is_a?(String) && value.start_with?("#") ? [value] : []
          elsif info.aggregate?
            Array(value).flat_map { |item| entity_refs_for(info.base, item) }
          else
            []
          end
        end

        def encode_scalar(value, info, map)
          return Year.encode(value) if map == "xs:year" && info.kind == :integer

          case value
          when P21::Enumeration
            if BOOLEAN_KINDS.include?(info.kind)
              Uos.logical_text(value.name)
            else
              value.name
            end
          when P21::Binary
            encode_binary(value.hex, map)
          else
            if info.kind == :binary && value.is_a?(String)
              encode_binary(value, map)
            elsif BOOLEAN_KINDS.include?(info.kind) && value.is_a?(String)
              Uos.logical_text(value)
            else
              value.to_s
            end
          end
        end

        def encode_binary(hex, map)
          return hex unless map == "xs:base64Binary"

          Base64.strict_encode64([hex].pack("H*"))
        end

        def reference_pid!(value, attribute)
          unless value.is_a?(String) && value.start_with?("#")
            label = attribute ? " '#{attribute.id}'" : ""
            raise Expressir::Error,
                  "expected an entity reference for attribute#{label}, " \
                  "got #{value.inspect}"
          end

          value
        end
      end

      # Configured clause 9 instance XML -> population, inverting the
      # writer's encodings so parse(emit(population)) is value-identical.
      class Reader < Base
        def initialize(schema, config)
          super
          @instances = {}
          @value_nodes = {}
          @synthetic_counter = 1
          build_entity_names
        end

        def parse(xml)
          doc = Moxml::Context.new.parse(xml)
          root = doc.root
          unless root&.name == "uos"
            raise Expressir::Error,
                  "not a uos document (root '#{root&.name}')"
          end

          @instances = {}
          @value_nodes = {}
          @inverse_observations = []
          @synthetic_counter = max_id_number(root) + 1
          value_nodes, instance_nodes = elems(root).partition do |node|
            value_instance_element?(node)
          end
          value_nodes.each { |node| index_value_node(node) }
          instance_nodes.each { |node| parse_top_instance(node) }
          reconstruct_inverted_attributes!
          P21::Population.new(instances: @instances)
        end

        private

        def build_entity_names
          @entity_by_name = {}
          @entities_by_downcase = Hash.new { |hash, key| hash[key] = [] }
          @tag_entities = {}
          Array(@schema.entities).each do |entity|
            name = entity_xml_name(entity)
            @entity_by_name[name] = entity
            @entities_by_downcase[name.downcase] << entity
            Array(@config.tag_values_for(entity.id)).each do |tag|
              @tag_entities[tag.to_s.downcase] = [entity, tag.to_s]
            end
          end
          @synthetic_by_name = {}
          @config.synthetic_directives.each do |directive|
            name = synthetic_entity_name(directive)
            @synthetic_by_name[name.downcase] = directive
          end
          @config.new_entity_directives.each do |directive|
            next unless directive.name

            entity = virtual_new_entity(directive)
            @entity_by_name[directive.name] = entity
            @entities_by_downcase[directive.name.downcase] << entity
          end
          build_value_element_names
        end

        def synthetic_entity_name(directive)
          return directive.name if directive.name

          directive.synthetic.to_s.split(/\s+/).reject(&:empty?)
            .map { |id| @config.xml_name(id) }.join("-")
        end

        def build_value_element_names
          @value_element_names = {}
          TypeInfo::BASE_WRAPPERS.each_value do |name|
            @value_element_names[name.downcase] = true
          end
          TypeInfo::STRING_MAP_WRAPPERS.each_value do |name|
            @value_element_names[name.downcase] = true
          end
          %w[hexBinary-wrapper base64Binary-wrapper].each do |name|
            @value_element_names[name.downcase] = true
          end
          Array(@schema.types).each do |type|
            info = TypeInfo.resolve(@schema, type.underlying_type,
                                    type_ids: [type.id]).dup
            info.defined_type = type
            name = TypeInfo.instance_element_name(info, @config)
            @value_element_names[name.downcase] = true if name
          end
        end

        def value_instance_element?(node)
          return false if node.name == "complexEntity"
          return false if entity_for_name_or_nil(node.name)
          return true if node.name.to_s.start_with?("Seq-")

          @value_element_names[node.name.to_s.downcase] == true
        end

        def index_value_node(node)
          id = plain_attributes(node)["id"]
          unless id
            raise Expressir::Error,
                  "value instance element '#{node.name}' has no id"
          end

          @value_nodes[id] = node
        end

        def entity_for_name(name)
          entity, = resolve_instance_name(name)
          return entity if entity

          raise Expressir::Error,
                "element '#{name}' does not match any entity of " \
                "schema '#{@schema.id}'"
        end

        def resolve_instance_name(name)
          entity = @entity_by_name[name]
          return [entity, nil] if entity

          candidates = @entities_by_downcase[name.to_s.downcase]
          return [candidates.first, nil] if candidates.length == 1

          tag = @tag_entities[name.to_s.downcase]
          return [tag[0], tag[1]] if tag && candidates.empty?

          [nil, nil]
        end

        def parse_top_instance(node)
          pid = required_pid(node)
          if (directive = @synthetic_by_name[node.name.to_s.downcase])
            @instances[pid] = parse_synthetic_record(directive, node)
          elsif node.name == "complexEntity"
            @instances[pid] = parse_complex_record(node, pid: pid)
          else
            entity, tag_value = resolve_instance_name(node.name)
            unless entity
              raise Expressir::Error,
                    "element '#{node.name}' does not match any entity of " \
                    "schema '#{@schema.id}'"
            end

            @instances[pid] = parse_entity_content(entity, node,
                                                   tag_value: tag_value,
                                                   pid: pid)
          end
        end

        def required_pid(node)
          id = plain_attributes(node)["id"]
          unless id
            raise Expressir::Error,
                  "instance element '#{node.name}' has no id"
          end

          pid_from_id_value(id)
        end

        def parse_complex_record(node, pid: nil)
          roles = elems(node).map do |role|
            entity = entity_for_name(role.name)
            parse_entity_content(entity, role, pid: pid)
          end
          P21::ComplexRecord.new(roles)
        end

        # 10.3.3.1/8.5.4.5: reconstruct the complex entity roles from
        # the synthetic entity instance element.
        def parse_synthetic_record(directive, node)
          entities = directive.synthetic.to_s.split(/\s+/)
            .reject(&:empty?).map { |name| entity_for_name(name) }
          all_specs = entities.flat_map do |entity|
            attribute_specs(entity, entity_ids_for(entity))
          end
          grouped = {}
          no_tag_specs = []
          all_specs.each do |spec|
            if spec[:representation] == "no-tag"
              no_tag_specs << spec
              next
            end
            key = spec[:attribute].id&.safe_downcase || spec[:name]
            if (existing = grouped[key])
              existing[:mapped_targets] += spec[:mapped_targets]
            else
              grouped[key] = spec.dup
            end
          end
          specs = no_tag_specs + grouped.values
          mapped = parse_content_for_specs(specs, node, entities.first)
          P21::ComplexRecord.new(
            entities.map { |entity| build_record(entity, mapped[entity] || {}) },
          )
        end

        def parse_entity_content(entity, node, tag_value: nil, pid: nil)
          entity_ids = entity_ids_for(entity)
          specs = attribute_specs(entity, entity_ids)
          mapped = parse_content_for_specs(specs, node, entity, pid: pid)
          apply_tag_source(entity, entity_ids, mapped, tag_value) if tag_value
          build_record(entity, mapped[entity] || {})
        end

        def apply_tag_source(entity, entity_ids, mapped, tag_value)
          attribute = tag_source_attribute(entity)
          return unless attribute

          info = TypeInfo.resolve(@schema, attribute.type)
          map = scalar_map_for(info, entity_ids: entity_ids,
                                     attribute_id: attribute.id)
          store_mapped(mapped, entity,
                       slot_index(entity, attribute),
                       decode_scalar(tag_value, info, map), overwrite: false)
        end

        def attribute_specs(entity, entity_ids)
          specs = []
          closure_attributes(entity).each do |attribute|
            next unless @config.attribute_kept?(
              attribute_id: attribute.id, entity_ids: entity_ids,
            )
            next unless inverted_kept?(entity_ids, attribute)

            info = TypeInfo.resolve(@schema, attribute.type)
            representation = representation_for(entity_ids, attribute, info)
            ref = attribute_ref(entity_ids, attribute)
            representation = ref_representation(representation, info) if ref
            content = effective_content_for(entity_ids, attribute, info)
            content = "ref" if inversion_for(entity_ids, attribute)
            spec = {
              entity: entity,
              owner_entity: entity,
              attribute: attribute,
              info: info,
              representation: representation,
              content: content,
              use_id: use_id_for(entity_ids, attribute),
              map: scalar_map_for(
                info, entity_ids: entity_ids, attribute_id: attribute.id
              ),
              name: ref ? ref_local_name(ref) : attribute_xml_name(entity_ids, attribute),
              ref: ref,
              entity_ids: entity_ids,
              slot: slot_index(entity, attribute),
              mapped_key: entity,
              mapped_targets: [[entity, slot_index(entity, attribute)]],
            }
            specs << spec
            next unless representation == "no-tag"

            spec[:no_tag_children] = no_tag_child_specs(spec)
            specs.concat(spec[:no_tag_children])
          end
          specs.concat(inverse_reader_specs(entity, entity_ids))
          validate_spec_names!(specs, entity)
          specs
        end

        # 9.3.1.3: inverse attribute values are derived from the
        # population's explicit relationships, so the reader consumes
        # and discards them instead of storing a slot value.
        def inverse_reader_specs(entity, entity_ids)
          inverse_specs_for(entity).map do |ispec|
            info = ispec[:info]
            ref = ispec[:ref]
            representation = ispec[:representation]
            representation = "attribute-tag" if representation == "no-tag"
            representation = ref_representation(representation, info) if ref
            {
              entity: entity,
              owner_entity: entity,
              attribute: ispec[:attribute],
              info: info,
              representation: representation,
              content: ispec[:content],
              use_id: false,
              map: scalar_map_for(
                info, entity_ids: entity_ids,
                      attribute_id: ispec[:attribute].id
              ),
              name: ref ? ref_local_name(ref) : ispec[:name],
              ref: ref,
              entity_ids: entity_ids,
              slot: nil,
              mapped_key: entity,
              mapped_targets: [[entity, nil]],
              inverse: true,
              source: ispec[:source],
            }
          end
        end

        def ref_local_name(ref)
          ref.to_s.split(":").last
        end

        # 9.4.6: the associated entity's attributes are parsed as if
        # they belonged to the owning entity.
        def no_tag_child_specs(parent)
          associated = parent[:info].entity
          entity_ids = entity_ids_for(associated)
          closure_attributes(associated).filter_map do |attribute|
            next unless @config.attribute_kept?(
              attribute_id: attribute.id, entity_ids: entity_ids,
            )
            next unless inverted_kept?(entity_ids, attribute)

            info = TypeInfo.resolve(@schema, attribute.type)
            {
              entity: associated,
              owner_entity: parent[:owner_entity],
              attribute: attribute,
              info: info,
              representation: representation_for(entity_ids, attribute, info),
              content: effective_content_for(entity_ids, attribute, info),
              use_id: use_id_for(entity_ids, attribute),
              map: scalar_map_for(
                info, entity_ids: entity_ids, attribute_id: attribute.id
              ),
              name: attribute_xml_name(entity_ids, attribute),
              entity_ids: entity_ids,
              slot: slot_index(associated, attribute),
              mapped_key: parent,
              mapped_targets: [[parent, slot_index(associated, attribute)]],
              no_tag_parent: parent,
            }
          end
        end

        def validate_spec_names!(specs, entity)
          seen = {}
          specs.each do |spec|
            next if spec[:representation] == "no-tag"
            next if spec[:representation] == "type-tag"
            next if spec[:representation] == "no-tag-simple"

            existing = seen[spec[:name].downcase]
            if existing && existing[:attribute] != spec[:attribute]
              raise Expressir::UsageError,
                    "no-tag attribute on entity '#{entity.id}' produces " \
                    "conflicting accessor '#{spec[:name]}' (10.2.5)"
            end
            seen[spec[:name].downcase] = spec
          end
        end

        def parse_content_for_specs(specs, node, owner_entity, pid: nil)
          mapped = {}
          parse_plain_xml_attributes(specs, node, mapped, pid: pid)
          parse_text_content(specs, node, mapped)
          parse_child_elements(specs, node, mapped, owner_entity, pid: pid)
          finalize_no_tag(specs, mapped)
          mapped
        end

        # 9.3.1.3: inverse attribute values carry the inverted
        # relationship; the inverted explicit attribute on the owning
        # entity (omitted when keep is not true) is reconstructed from
        # them so the population round-trips value-identically. An
        # inverted explicit aggregate is rebuilt as a set in
        # associated-instance order (9.3.1.3 NOTE: effectively a SET).
        def record_inverse_observation(pid, spec, value)
          return unless pid && spec[:source] && !value.nil?

          @inverse_observations << [pid, spec, value]
        end

        def reconstruct_inverted_attributes!
          return if @inverse_observations.empty?

          @inverse_observations.each do |associated_pid, spec, value|
            source = spec[:source]
            owner_entity = source[:owner]
            attribute_id = source[:attribute_id]
            next unless owner_entity && attribute_id

            owner_pids = value.is_a?(Array) ? value : [value]
            owner_pids.compact.each do |owner_pid|
              next unless owner_pid.is_a?(String) &&
                owner_pid.start_with?("#")

              record = @instances[owner_pid]
              next unless record

              apply_inverse_relation(record, owner_entity, attribute_id,
                                     associated_pid)
            end
          end
        end

        def apply_inverse_relation(record, owner_entity, attribute_id,
                                   associated_pid)
          each_owner_role(owner_entity, record) do |entity, part|
            attribute = @slots.attribute_for(entity, attribute_id)
            next unless attribute

            slot = @slots.slots_for(entity)[attribute_id.safe_downcase]
            next unless slot

            info = TypeInfo.resolve(@schema, attribute.type)
            current = part.params[slot]
            if info.aggregate?
              list = current.is_a?(Array) ? current.dup : []
              list << associated_pid unless list.include?(associated_pid)
              part.params[slot] = list
            elsif info.entity? && (current.nil? || current == :unset)
              part.params[slot] = associated_pid
            end
          end
        end

        def store_mapped(mapped, entity, slot, value, overwrite: true)
          return if slot.nil?

          bucket = (mapped[entity] ||= {})
          return if !overwrite && bucket.key?(slot)

          bucket[slot] = value
        end

        def store_spec_mapped(mapped, spec, value, overwrite: true)
          targets = spec[:mapped_targets] || [[spec[:mapped_key], spec[:slot]]]
          targets.each do |key, slot|
            store_mapped(mapped, key, slot, value, overwrite: overwrite)
          end
        end

        def build_record(entity, mapped)
          size = @slots.slots_for(entity).size
          params = Array.new(size) { |index| mapped[index] || :unset }
          P21::Record.new(entity.id.upcase, params)
        end

        def slot_index(entity, attribute)
          @slots.slots_for(entity)[attribute.id&.safe_downcase]
        end

        def parse_plain_xml_attributes(specs, node, mapped, pid: nil)
          content_specs = specs.select do |spec|
            spec[:representation] == "attribute-content"
          end
          attributes = plain_attributes(node)
          unless attributes.empty?
            content_by_name = content_specs.to_h { |s| [s[:name], s] }
            content_by_name_down = content_specs.to_h do |spec|
              [spec[:name].downcase, spec]
            end
            attributes.each do |name, value|
              spec =
                if name == "id"
                  content_by_name["id"]
                else
                  content_by_name[name] || content_by_name_down[name.downcase]
                end
              next if name == "id" && spec.nil?

              unless spec
                raise Expressir::Error,
                      "entity '#{spec_owner(specs)}' has no attribute " \
                      "'#{name}'"
              end
              decoded = decode_attribute_content(spec, value)
              if spec[:inverse]
                record_inverse_observation(pid, spec, decoded)
              else
                store_spec_mapped(mapped, spec, decoded)
              end
            end
          end
          parse_ref_attributes(content_specs, node, mapped, pid: pid)
        end

        # 10.2.19: a ref in the attribute-content form names an external
        # accessor attribute (possibly namespace-qualified).
        def parse_ref_attributes(content_specs, node, mapped, pid: nil)
          ref_specs = content_specs.select { |spec| spec[:ref] }
          return if ref_specs.empty?

          qualified = qualified_attributes(node)
          plain = plain_attributes(node)
          ref_specs.each do |spec|
            ref = spec[:ref].to_s
            value = if ref.include?(":")
                      qualified[ref]
                    else
                      plain[ref]
                    end
            next if value.nil?

            decoded = decode_attribute_content(spec, value)
            if spec[:inverse]
              record_inverse_observation(pid, spec, decoded)
            else
              store_spec_mapped(mapped, spec, decoded)
            end
          end
        end

        def qualified_attributes(node)
          node.attributes.each_with_object({}) do |attribute, result|
            next if attribute.name.to_s.start_with?("xmlns")

            qname = attribute.qualified_name.to_s
            qname = attribute.name.to_s if qname.empty?
            result[qname] ||= attribute.value
          end
        end

        def spec_owner(specs)
          specs.first ? specs.first[:owner_entity].id : "?"
        end

        def parse_text_content(specs, node, mapped)
          spec = specs.find do |candidate|
            candidate[:representation] == "no-tag-simple"
          end
          return unless spec

          text = direct_text(node).strip
          return if text.empty? || spec[:inverse]

          store_spec_mapped(mapped, spec,
                            decode_scalar(text, spec[:info], spec[:map]))
        end

        def parse_child_elements(specs, node, mapped, owner_entity, pid: nil)
          accessor_specs = specs.select do |spec|
            ACCESSOR_REPRESENTATIONS.include?(spec[:representation])
          end
          accessor_by_name = accessor_specs.to_h { |s| [s[:name], s] }
          accessor_by_name_down = accessor_specs.to_h do |spec|
            [spec[:name].downcase, spec]
          end
          type_tag_specs = specs.select do |spec|
            spec[:representation] == "type-tag"
          end
          elems(node).each do |child|
            spec = accessor_by_name[child.name] ||
              accessor_by_name_down[child.name.downcase]
            if spec
              value = decode_element_value(spec, child)
              if spec[:inverse]
                record_inverse_observation(pid, spec, value)
              else
                store_spec_mapped(mapped, spec, value)
              end
              next
            end
            type_tag_spec = match_type_tag_spec(type_tag_specs, child)
            if type_tag_spec
              value = decode_type_tag_child(type_tag_spec, child)
              if type_tag_spec[:inverse]
                record_inverse_observation(pid, type_tag_spec, value)
              else
                assign_type_tag_decoded_value(mapped, type_tag_spec, value)
              end
              next
            end
            raise Expressir::Error,
                  "entity '#{owner_entity.id}' has no attribute for element " \
                  "'#{child.name}'"
          end
        end

        def finalize_no_tag(specs, mapped)
          specs.each do |spec|
            next unless spec[:representation] == "no-tag"

            associated = spec[:info].entity
            sub = mapped[spec]
            next if sub.nil? || sub.empty?

            record = build_record(associated, sub)
            store_spec_mapped(mapped, spec, register_nested(record))
          end
        end

        def assign_type_tag_value(mapped, spec, child)
          assign_type_tag_decoded_value(mapped, spec,
                                        decode_type_tag_child(spec, child))
        end

        def assign_type_tag_decoded_value(mapped, spec, value)
          targets = spec[:mapped_targets] ||
            [[spec[:mapped_key], spec[:slot]]]
          first_key, first_slot = targets.first
          if spec[:info].aggregate?
            bucket = (mapped[first_key] ||= {})
            array = bucket[first_slot] ||= []
            array << value
            targets.each do |key, slot|
              next if key == first_key && slot == first_slot

              (mapped[key] ||= {})[slot] = array
            end
          else
            if (mapped[first_key] || {}).key?(first_slot)
              raise Expressir::Error,
                    "entity '#{spec[:entity].id}' attribute " \
                    "'#{spec[:attribute].id}' has more than one instance " \
                    "element"
            end
            store_spec_mapped(mapped, spec, value)
          end
        end

        def match_type_tag_spec(specs, child)
          return nil if specs.empty?

          actual = entity_for_name_or_nil(child.name)
          candidates = specs.select do |spec|
            type_tag_matches?(spec, child, actual)
          end
          return nil if candidates.empty?
          if candidates.length > 1
            raise Expressir::UsageError,
                  "more than one type-tag attribute matches element " \
                  "'#{child.name}' (10.2.5)"
          end

          candidates.first
        end

        def type_tag_matches?(spec, child, actual)
          info = spec[:info]
          if info.entity?
            return actual && subtype_or_same?(actual, info.entity)
          end

          if info.aggregate?
            base = info.base
            if base.entity?
              return actual && subtype_or_same?(actual, base.entity)
            end

            name = TypeInfo.instance_element_name(base, @config,
                                                  map: scalar_map_for(base))
            return name && child.name.to_s.casecmp?(name)
          end
          if info.defined_type || info.enumeration?
            name = TypeInfo.instance_element_name(info, @config,
                                                  map: spec[:map])
            return name && child.name.to_s.casecmp?(name)
          end

          false
        end

        def decode_type_tag_child(spec, child)
          info = spec[:info]
          if info.entity?
            return decode_entity_instance_child(child)
          end

          if info.aggregate?
            base = info.base
            if base.entity?
              return decode_entity_instance_child(child)
            end
            return resolve_value_node(ref, spec, base) if
              (ref = plain_attributes(child)["ref"])

            return decode_scalar(child.text, base, scalar_map_for(base))
          end
          if info.defined_type || info.enumeration?
            return resolve_value_node(ref, spec, info) if
              (ref = plain_attributes(child)["ref"])

            return decode_scalar(child.text, info, spec[:map])
          end

          decode_scalar(child.text, info, spec[:map])
        end

        def entity_for_name_or_nil(name)
          entity, = resolve_instance_name(name)
          entity
        end

        def subtype_or_same?(actual, declared)
          return false unless actual && declared
          return true if actual.id == declared.id

          Array(actual.supertype_closure).any? do |supertype|
            supertype.id == declared.id
          end
        end

        def decode_attribute_content(spec, text)
          info = spec[:info]
          if info.entity?
            pid_from_id_value(text)
          elsif info.aggregate?
            if spec[:content] != "ref" &&
                tagless_at?(spec, info, 0)
              decode_inline_aggregate(spec, text)
            else
              resolve_value_node(text, spec, info)
            end
          elsif spec[:content] == "ref"
            resolve_value_node(text, spec, info)
          else
            decode_scalar(text, info, spec[:map])
          end
        end

        def decode_inline_aggregate(spec, text)
          base = spec[:info].base
          return [] if text.empty?

          if base.entity?
            text.split(/\s+/).map { |id| pid_from_id_value(id) }
          else
            base_map = scalar_map_for(base)
            text.split(/\s+/).map do |item|
              decode_scalar(item, base, base_map)
            end
          end
        end

        def decode_element_value(spec, element)
          case spec[:representation]
          when "attribute-tag"
            decode_attribute_tag(spec, element)
          when "double-tag"
            decode_double_tag(spec, element)
          else
            raise Expressir::Error,
                  "unsupported attribute representation " \
                  "'#{spec[:representation]}'"
          end
        end

        def decode_attribute_tag(spec, element)
          info = spec[:info]
          if info.entity?
            ref = plain_attributes(element)["ref"]
            return pid_from_id_value(ref) if ref

            decode_attribute_tag_value(spec, element)
          elsif (ref = plain_attributes(element)["ref"])
            resolve_value_node(ref, spec, info)
          elsif info.aggregate?
            decode_aggregate_node(element, spec, info, depth: 0)
          else
            decode_scalar(element.text, info, spec[:map])
          end
        end

        # 9.4.3.4: the accessor element carries the associated entity's
        # attributes; id is absent (synthesized when no XML id).
        def decode_attribute_tag_value(spec, element)
          entity = xsi_type_entity(element) || spec[:info].entity
          record = parse_entity_content(entity, element)
          register_nested(record)
        end

        def decode_double_tag(spec, element)
          info = spec[:info]
          children = elems(element)
          if info.entity?
            unless children.length == 1
              raise Expressir::Error,
                    "double-tag accessor '#{spec[:name]}' must contain " \
                    "one instance element"
            end

            return decode_entity_instance_child(children.first)
          end
          unless children.length == 1
            raise Expressir::Error,
                  "double-tag accessor '#{spec[:name]}' must contain " \
                  "one instance element"
          end

          child = children.first
          ref = plain_attributes(child)["ref"]
          return resolve_value_node(ref, spec, info) if ref

          decode_value_node(child, spec, info)
        end

        def decode_value_node(node, spec, info, depth: 0)
          if info.aggregate?
            decode_aggregate_node(node, spec, info, depth: depth)
          else
            decode_scalar(node.text, info, spec[:map] || scalar_map_for(info))
          end
        end

        def resolve_value_node(ref, spec, info)
          node = @value_nodes[ref]
          unless node
            raise Expressir::Error,
                  "reference '#{ref}' has no value instance element"
          end

          decode_value_node(node, spec, info)
        end

        def decode_entity_instance_child(element, spec: nil)
          ref = plain_attributes(element)["ref"]
          return pid_from_id_value(ref) if ref

          if element.name == "complexEntity"
            record = parse_complex_record(element)
            return register_nested(record)
          end

          entity, tag_value = resolve_instance_name(element.name)
          actual = entity || (spec && spec[:info].entity)
          unless actual
            raise Expressir::Error,
                  "element '#{element.name}' does not match any entity of " \
                  "schema '#{@schema.id}'"
          end

          record = parse_entity_content(actual, element, tag_value: tag_value)
          id = plain_attributes(element)["id"]
          if id
            pid = pid_from_id_value(id)
            @instances[pid] ||= record
            pid
          else
            register_nested(record)
          end
        end

        def register_nested(record)
          pid = synthetic_pid
          @instances[pid] = record
          pid
        end

        def synthetic_pid
          pid = "##{@synthetic_counter}"
          @synthetic_counter += 1
          pid
        end

        # 9.8: decode an aggregate value from an element (accessor,
        # instance element or row) inverting the writer's encodings.
        def decode_aggregate_node(node, spec, info, depth:)
          base = info.base
          unless base
            raise Expressir::Error,
                  "unresolved aggregate base type for " \
                  "'#{spec[:attribute].id}'"
          end
          if base.aggregate?
            flatten = @config.flatten_for(
              type_ids: info.type_ids, entity_ids: spec[:entity_ids],
              attribute_id: spec[:attribute].id, aggregate_depth: depth
            )
            if flatten || array_of_array?(info)
              decode_serialized_array(node, spec, info, depth)
            else
              elems(node).map do |row|
                decode_aggregate_node(row, spec, base, depth: depth + 1)
              end
            end
          elsif tagless_at?(spec, info, depth)
            decode_tagless_text(node.text, base, spec)
          else
            content = component_content_for(spec[:entity_ids], spec[:attribute],
                                            info)
            use_id = @config.aggregate_use_id?(
              attribute_id: spec[:attribute].id,
              entity_ids: spec[:entity_ids], depth: depth
            )
            elems(node).map do |child|
              decode_component_element(spec, info, base, child, content,
                                       use_id, depth)
            end
          end
        end

        def decode_serialized_array(node, spec, info, depth)
          attrs = plain_attributes(node)
          dims = attrs["arraySize"]&.split(/\s+/)
            &.map(&:to_i) || []
          base_info = deepest_base_info(info)
          content = component_content_for(spec[:entity_ids], spec[:attribute],
                                          info)
          children = elems(node)
          if children.any? { |child| plain_attributes(child)["pos"] }
            return decode_ragged_serialized_array(
              spec, info, children, dims, base_info, content, depth
            )
          end
          if base_info.entity? || content == "ref" ||
              !tagless_at?(spec, info, depth)
            use_id = @config.aggregate_use_id?(
              attribute_id: spec[:attribute].id,
              entity_ids: spec[:entity_ids], depth: depth
            )
            flat = children.map do |child|
              decode_component_element(spec, info, base_info, child, content,
                                       use_id, depth)
            end
          else
            flat = decode_tagless_text(node.text, base_info, spec)
          end
          reshape(flat, dims)
        end

        # 9.8.5.3: multi-dimensional fallback for ragged flattened
        # aggregates - pos indices place each deepest value.
        def decode_ragged_serialized_array(spec, info, children, dims,
                                           base_info, content, depth)
          kinds = aggregate_kinds_chain(info)
          use_id = @config.aggregate_use_id?(
            attribute_id: spec[:attribute].id,
            entity_ids: spec[:entity_ids], depth: depth
          )
          root = Array.new(dims[0] || 0)
          children.each do |child|
            value = decode_component_element(spec, info, base_info, child,
                                             content, use_id, depth)
            indices = ragged_indices(child, kinds)
            place_ragged(root, indices, value)
          end
          normalize_ragged(root, kinds.length)
        end

        def aggregate_kinds_chain(info)
          kinds = []
          current = info
          while current.aggregate?
            kinds << aggregate_kind(current.aggregate)
            current = current.base
          end
          kinds
        end

        def ragged_indices(child, kinds)
          raw = plain_attributes(child)["pos"].to_s.split(/\s+/).map(&:to_i)
          unless raw.length == kinds.length
            raise Expressir::Error,
                  "pos '#{raw.join(' ')}' does not match the aggregate nesting"
          end

          raw.each_with_index.map do |position, level|
            index = kinds[level] == :array ? position : position - 1
            if index.negative?
              raise Expressir::Error,
                    "pos '#{raw.join(' ')}' has an invalid position"
            end
            index
          end
        end

        def place_ragged(root, indices, value)
          cursor = root
          indices.each_with_index do |index, level|
            if level == indices.length - 1
              cursor[index] = value
            else
              cursor[index] = [] unless cursor[index].is_a?(Array)
              cursor = cursor[index]
            end
          end
        end

        def normalize_ragged(node, levels)
          return node unless node.is_a?(Array) && levels > 1

          node.each_index do |index|
            item = node[index]
            node[index] = if item.is_a?(Array)
                            normalize_ragged(item, levels - 1)
                          else
                            []
                          end
          end
          node
        end

        def reshape(values, dims)
          return values if dims.nil? || dims.empty?
          return values.first(dims.first || 0) if dims.length == 1

          rest = dims[1..]
          per = rest.empty? ? 1 : rest.inject(:*)
          (0...dims.first).map do |index|
            reshape(values.slice(index * per, per) || [], rest)
          end
        end

        def decode_tagless_text(text, base, _spec)
          value = text.to_s.strip
          return [] if value.empty?

          if base.entity?
            return value.split(/\s+/).map { |id| pid_from_id_value(id) }
          end

          base_map = scalar_map_for(base)
          value.split(/\s+/).map { |item| decode_scalar(item, base, base_map) }
        end

        def decode_component_element(spec, _outer_info, base, element, _content,
                                     _use_id, depth)
          if base.entity?
            ref = plain_attributes(element)["ref"]
            return pid_from_id_value(ref) if ref

            return decode_entity_instance_child(element, spec: spec)
          end
          if base.aggregate?
            return decode_aggregate_node(element, spec, base, depth: depth + 1)
          end

          ref = plain_attributes(element)["ref"]
          return resolve_value_node(ref, spec, base) if ref

          decode_scalar(element.text, base, scalar_map_for(base))
        end

        def tagless_at?(spec, info, depth)
          aggregate_tagless?(spec[:entity_ids], spec[:attribute].id, info,
                             aggregate_depth: depth)
        end

        def decode_scalar(text, info, map)
          case info.kind
          when :boolean
            P21::Enumeration.new(Uos.logical_item(text, %w[T F]))
          when :logical
            P21::Enumeration.new(Uos.logical_item(text, %w[T F UNKNOWN]))
          when :enumeration
            P21::Enumeration.new(text)
          when :binary
            P21::Binary.new(decode_binary(text, map))
          when :integer
            map == "xs:year" ? Year.decode(text) : Uos.numeric(text)
          when :real, :number
            Uos.numeric(text)
          else
            text
          end
        end

        def decode_binary(text, map)
          return text unless map == "xs:base64Binary"

          Base64.strict_decode64(text).unpack1("H*").upcase
        end

        def xsi_type_entity(element)
          type_value = xsi_attributes(element)["type"]
          return nil unless type_value

          local = type_value.split(":").last
          entity_for_name_or_nil(local)
        end

        def plain_attributes(node)
          node.attributes.each_with_object({}) do |attribute, result|
            next if attribute.name.start_with?("xmlns")

            namespace = attribute.namespace
            next if namespace&.href

            result[attribute.name] = attribute.value
          end
        end

        def xsi_attributes(node)
          node.attributes.each_with_object({}) do |attribute, result|
            next unless attribute.qualified_name.to_s.start_with?("xsi:")

            result[attribute.name] = attribute.value
          end
        end

        def direct_text(node)
          node.children.grep_v(Moxml::Element).map(&:text).join
        end

        def pid_from_id_value(value)
          "##{value.to_s.delete_prefix('id')}"
        end

        def elems(node)
          node.children.grep(Moxml::Element)
        end

        def max_id_number(root)
          max = 0
          stack = [root]
          until stack.empty?
            node = stack.pop
            next unless node.is_a?(Moxml::Element)

            id = node.attribute("id")&.value
            match = id&.match(/\Aid(\d+)\z/)
            if match
              number = match[1].to_i
              max = number if number > max
            end
            node.children.each do |child|
              stack << child if child.is_a?(Moxml::Element)
            end
          end
          max
        end
      end
    end
  end
end
