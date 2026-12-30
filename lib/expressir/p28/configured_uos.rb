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
    # - keep="false" attributes are omitted (10.2.11).
    #
    # Residual directives (no-tag, inverse, synthetic/new, tag-source,
    # flatten nested aggregates, aggregate-content, content="ref" on
    # non-entity values) are parsed and validated by Configuration and
    # registered divergence D-04; directives outside the applied set
    # leave the default representation in place.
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

        def entity_ids_for(entity)
          [entity.id] + Array(entity.supertype_closure).map(&:id)
        end

        def entity_xml_name(entity)
          @config.name_for(entity.id, kind: :entity)
        end

        def attribute_xml_name(entity_ids, attribute)
          @config.name_for(
            attribute.id, kind: :attribute, entity_ids: entity_ids,
                          attribute_id: attribute.id
          )
        end

        def attribute_for_slot(entity, index)
          name = Uos.attribute_name(@slots, entity, index)
          return nil unless name

          Uos.find_attribute_decl(entity, name)
        end

        def closure_attributes(entity)
          (entity.supertype_closure.to_a + [entity])
            .flat_map { |decl| Array(decl.attributes) }
            .select do |attr|
              attr.instance_of?(Model::Declarations::Attribute)
            end
            .reject do |attr|
              attr.respond_to?(:kind) &&
                [Model::Declarations::Attribute::DERIVED,
                 Model::Declarations::Attribute::INVERSE].include?(attr.kind)
            end
            .uniq { |attr| attr.id&.safe_downcase }
        end

        # Clause 9.4/10.5.1 representation with the D-04 residual
        # fallbacks mirrored by the XSD derivation.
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

        def representation_for(entity_ids, attribute, info)
          exp_attribute = @config.exp_attribute_for(
            type_kind: info.entity? ? :entity : :other,
            entity_ids: entity_ids, attribute_id: attribute.id
          )
          applied_representation(exp_attribute, info)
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
          effective_content(raw, use_id, exp_type)
        end

        def effective_content(content, use_id, exp_type)
          return "value" if use_id
          return "value" if content == "value"
          return "ref" if content == "ref"
          return "value" if exp_type == "value"

          "ref"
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

        def default_tagless?(info)
          base = info.base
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
          attributes["schema"] = @schema_ref if @schema_ref
          attributes["configuration"] = @configuration_ref if
            @configuration_ref
          uos.set_attributes(attributes)
          @doc.add_child(uos)
          @population.instances.each do |pid, record|
            next if @nested_pids[pid]

            uos.add_child(instance_element(pid, record))
          end
          @doc.to_xml
        end

        private

        # 9.4.1/10.2.2: instances whose attribute position encodes
        # content="value" (or exp-type="value"/use-id="true") are
        # represented by value inside the owning instance element and
        # are not repeated as independent instances (9.3.1).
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
                next unless value.is_a?(String) && value.start_with?("#")

                attribute = attribute_for_slot(entity, index)
                next unless attribute

                info = TypeInfo.resolve(@schema, attribute.type)
                next unless info.entity?
                next if representation_for(entity_ids, attribute,
                                           info) == "attribute-content"
                next unless effective_content_for(entity_ids, attribute,
                                                  info) == "value"

                target = @population.instances[value]
                next unless target

                @nested_pids[value] = true
                queue << value
              end
            end
          end
        end

        def each_entity_record(record, &)
          if record.is_a?(P21::ComplexRecord)
            record.records.each do |part|
              entity = entity_for_keyword(part.keyword)
              yield(entity, part) if entity
            end
          else
            entity = entity_for_keyword(record.keyword)
            yield(entity, record) if entity
          end
        end

        def instance_element(pid, record)
          if record.is_a?(P21::ComplexRecord)
            complex_entity_element(pid, record)
          else
            entity = entity_for_keyword(record.keyword)
            unless entity
              raise Expressir::Error,
                    "no entity matches Part 21 keyword '#{record.keyword}'"
            end

            entity_record_element(entity, record, id: Uos.instance_id(pid))
          end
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
              entity_record_element(entity, part, id: nil),
            )
          end
          node
        end

        def entity_record_element(entity, record, id: nil)
          node = @doc.create_element(
            "#{@prefix}:#{entity_xml_name(entity)}",
          )
          node.set_attributes("id" => id) if id
          encode_entity_attributes(entity, record, node)
          node
        end

        def encode_entity_attributes(entity, record, node)
          entity_ids = entity_ids_for(entity)
          text_content = nil
          record.params.each_with_index do |value, index|
            next if SKIPPED_PARAMETER_VALUES.include?(value)

            attribute = attribute_for_slot(entity, index)
            next unless attribute
            next unless @config.attribute_kept?(
              attribute_id: attribute.id, entity_ids: entity_ids,
            )

            info = TypeInfo.resolve(@schema, attribute.type)
            text = encode_attribute(entity_ids, attribute, info, value, node)
            text_content = text unless text.nil?
          end
          node.content = text_content unless text_content.nil?
        end

        def encode_attribute(entity_ids, attribute, info, value, node)
          if value.is_a?(P21::TypedValue)
            raise Expressir::Error,
                  "typed parameter values are outside the v1 configured " \
                  "binding (TODO.p28/05 boundary)"
          end

          representation = representation_for(entity_ids, attribute, info)
          content = effective_content_for(entity_ids, attribute, info)
          scalar_map = scalar_map_for(
            info, entity_ids: entity_ids, attribute_id: attribute.id
          )
          case representation
          when "attribute-content"
            encode_attribute_content(
              entity_ids, attribute, info, value, node, scalar_map
            )
            nil
          when "double-tag"
            node.add_child(
              double_tag_element(entity_ids, attribute, info, value, content,
                                 scalar_map),
            )
            nil
          when "type-tag"
            encode_type_tag(entity_ids, attribute, info, value, node, content)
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

        def encode_attribute_content(entity_ids, attribute, info, value, node,
                                     scalar_map)
          name = attribute_xml_name(entity_ids, attribute)
          text =
            if info.entity?
              target_pid = reference_pid!(value, attribute)
              Uos.instance_id(target_pid)
            elsif info.aggregate?
              encode_inline_aggregate(entity_ids, attribute, info, value,
                                      scalar_map)
            else
              encode_scalar(value, info, scalar_map)
            end
          node.set_attributes(name => text)
        end

        # 8.6.3/9.4.2: an accessor attribute can carry a list-of-values
        # aggregate only; sequence-of-elements aggregates use a
        # by-value Seq-* instance element (outside the v1 surface).
        def encode_inline_aggregate(entity_ids, attribute, info, value,
                                    _scalar_map)
          tagless = tagless_for(entity_ids, attribute.id, info)
          unless tagless
            raise Expressir::UsageError,
                  "exp-attribute=\"attribute-content\" on a " \
                  "sequence-of-elements aggregate is outside the v1 " \
                  "configured binding (D-04)"
          end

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
                                  scalar_map)
          name = attribute_xml_name(entity_ids, attribute)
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
          elsif info.aggregate?
            encode_aggregate_accessor(entity_ids, attribute, info, value, node,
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
          encode_entity_attributes(actual, record, node)
        end

        def double_tag_element(entity_ids, attribute, info, value, content,
                               scalar_map)
          name = attribute_xml_name(entity_ids, attribute)
          node = @doc.create_element(name)
          use_id = use_id_for(entity_ids, attribute)
          if info.entity?
            node.add_child(
              entity_value_element(info.entity, value, nested: content == "value",
                                                       use_id: use_id),
            )
          else
            node.add_child(simple_instance_element(value, info, scalar_map))
          end
          node
        end

        def encode_type_tag(entity_ids, attribute, info, value, node, content)
          target = entity_value_element(
            info.entity, value,
            nested: content == "value",
            use_id: use_id_for(entity_ids, attribute)
          )
          node.add_child(target)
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
          element_name = "#{@prefix}:#{entity_xml_name(actual)}"
          if nested && record
            if use_id && @nested_emitted[target_pid]
              return reference_instance_element(element_name, target_pid)
            end

            @nested_emitted[target_pid] = true
            node = @doc.create_element(element_name)
            node.set_attributes("id" => Uos.instance_id(target_pid)) if use_id
            encode_entity_attributes(actual, record, node)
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

        def encode_aggregate_accessor(entity_ids, attribute, info, value, node,
                                      scalar_map)
          tagless = tagless_for(entity_ids, attribute.id, info)
          values = Array(value)
          base = info.base
          unless base
            raise Expressir::Error,
                  "unresolved aggregate base type for '#{attribute.id}'"
          end
          if base.aggregate?
            raise Expressir::UsageError,
                  "nested aggregates are outside the v1 configured " \
                  "binding (D-04)"
          end

          if tagless
            encode_tagless_aggregate(node, base, values, scalar_map)
          else
            encode_sequence_aggregate(node, base, values)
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
        def encode_sequence_aggregate(node, base, values)
          values.each do |item|
            node.add_child(component_element(base, item))
          end
          node
        end

        def component_element(base, value)
          if base.entity?
            target_pid = reference_pid!(value, nil)
            record = @population.instances[target_pid]
            actual = record ? entity_for_keyword(record.keyword) : nil
            actual ||= base.entity
            reference_instance_element(
              "#{@prefix}:#{entity_xml_name(actual)}", target_pid
            )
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
          name = TypeInfo.instance_element_name(info, @config,
                                                map: scalar_map)
          element_name =
            if info.defined_type
              "#{@prefix}:#{name}"
            else
              "exp:#{name}"
            end
          node = @doc.create_element(element_name)
          node.content = encode_scalar(value, info, scalar_map)
          node
        end

        def encode_scalar(value, info, map)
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
          @synthetic_counter = max_id_number(root) + 1
          elems(root).each { |node| parse_top_instance(node) }
          P21::Population.new(instances: @instances)
        end

        private

        def build_entity_names
          @entity_by_name = {}
          @entities_by_downcase = Hash.new { |hash, key| hash[key] = [] }
          Array(@schema.entities).each do |entity|
            name = entity_xml_name(entity)
            @entity_by_name[name] = entity
            @entities_by_downcase[name.downcase] << entity
          end
        end

        def entity_for_name(name)
          entity = @entity_by_name[name]
          return entity if entity

          candidates = @entities_by_downcase[name.to_s.downcase]
          return candidates.first if candidates.length == 1

          raise Expressir::Error,
                "element '#{name}' does not match any entity of " \
                "schema '#{@schema.id}'"
        end

        def parse_top_instance(node)
          pid = required_pid(node)
          if node.name == "complexEntity"
            @instances[pid] = parse_complex_record(node)
          else
            entity = entity_for_name(node.name)
            @instances[pid] = parse_entity_content(entity, node)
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

        def parse_complex_record(node)
          roles = elems(node).map do |role|
            entity = entity_for_name(role.name)
            parse_entity_content(entity, role)
          end
          P21::ComplexRecord.new(roles)
        end

        def parse_entity_content(entity, node)
          entity_ids = entity_ids_for(entity)
          specs = attribute_specs(entity, entity_ids)
          mapped = {}
          parse_plain_xml_attributes(specs, entity, node, mapped)
          parse_text_content(specs, entity, node, mapped)
          parse_child_elements(specs, entity, node, mapped)
          build_record(entity, mapped)
        end

        def attribute_specs(entity, entity_ids)
          closure_attributes(entity).filter_map do |attribute|
            next unless @config.attribute_kept?(
              attribute_id: attribute.id, entity_ids: entity_ids,
            )

            info = TypeInfo.resolve(@schema, attribute.type)
            representation = representation_for(entity_ids, attribute, info)
            content = effective_content_for(entity_ids, attribute, info)
            {
              attribute: attribute,
              info: info,
              representation: representation,
              content: content,
              use_id: use_id_for(entity_ids, attribute),
              map: scalar_map_for(
                info, entity_ids: entity_ids, attribute_id: attribute.id
              ),
              name: attribute_xml_name(entity_ids, attribute),
              entity_ids: entity_ids,
            }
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

        def parse_plain_xml_attributes(specs, entity, node, mapped)
          attributes = plain_attributes(node)
          return if attributes.empty?

          content_specs = specs.select do |spec|
            spec[:representation] == "attribute-content"
          end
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
                    "entity '#{entity.id}' has no attribute " \
                    "'#{name}'"
            end

            index = slot_index(entity, spec[:attribute])
            mapped[index] = decode_attribute_content(spec, value)
          end
        end

        def parse_text_content(specs, entity, node, mapped)
          spec = specs.find do |candidate|
            candidate[:representation] == "no-tag-simple"
          end
          return unless spec

          text = direct_text(node).strip
          return if text.empty?

          index = slot_index(entity, spec[:attribute])
          mapped[index] = decode_scalar(text, spec[:info], spec[:map])
        end

        def parse_child_elements(specs, entity, node, mapped)
          accessor_specs = specs.select do |spec|
            ACCESSOR_REPRESENTATIONS.include?(spec[:representation])
          end
          accessor_by_name = accessor_specs.to_h { |s| [s[:name], s] }
          type_tag_specs = specs.select do |spec|
            spec[:representation] == "type-tag"
          end
          elems(node).each do |child|
            spec = accessor_by_name[child.name]
            if spec
              index = slot_index(entity, spec[:attribute])
              mapped[index] = decode_element_value(spec, child)
              next
            end
            type_tag_spec = match_type_tag_spec(type_tag_specs, child)
            if type_tag_spec
              index = slot_index(entity, type_tag_spec[:attribute])
              if mapped[index]
                raise Expressir::Error,
                      "entity '#{entity.id}' attribute " \
                      "'#{type_tag_spec[:attribute].id}' has more than " \
                      "one instance element"
              end
              mapped[index] = decode_entity_instance_child(child)
              next
            end
            raise Expressir::Error,
                  "entity '#{entity.id}' has no attribute for element " \
                  "'#{child.name}'"
          end
        end

        def match_type_tag_spec(specs, child)
          return nil if specs.empty?

          actual = entity_for_name_or_nil(child.name)
          return nil unless actual

          candidates = specs.select do |spec|
            subtype_or_same?(actual, spec[:info].entity)
          end
          return nil if candidates.empty?
          if candidates.length > 1
            raise Expressir::UsageError,
                  "more than one type-tag attribute matches entity " \
                  "'#{actual.id}' (10.2.5)"
          end

          candidates.first
        end

        def entity_for_name_or_nil(name)
          @entity_by_name[name] ||
            (@entities_by_downcase[name.to_s.downcase].first if
              @entities_by_downcase[name.to_s.downcase].length == 1)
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
            decode_inline_aggregate(spec, text)
          else
            decode_scalar(text, info, spec[:map])
          end
        end

        def decode_inline_aggregate(spec, text)
          tagless = tagless_for(
            spec[:entity_ids], spec[:attribute].id, spec[:info]
          )
          unless tagless
            raise Expressir::UsageError,
                  "exp-attribute=\"attribute-content\" on a " \
                  "sequence-of-elements aggregate is outside the v1 " \
                  "configured binding (D-04)"
          end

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
          elsif info.aggregate?
            decode_aggregate_accessor(spec, element)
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

            decode_entity_instance_child(children.first)
          elsif info.simple?
            unless children.length == 1
              raise Expressir::Error,
                    "double-tag accessor '#{spec[:name]}' must contain " \
                    "one instance element"
            end

            decode_scalar(children.first.text, info, spec[:map])
          else
            raise Expressir::UsageError,
                  "double-tag on aggregates is outside the v1 configured " \
                  "binding (D-04)"
          end
        end

        def decode_entity_instance_child(element)
          ref = plain_attributes(element)["ref"]
          return pid_from_id_value(ref) if ref

          if element.name == "complexEntity"
            record = parse_complex_record(element)
            return register_nested(record)
          end

          actual = entity_for_name(element.name)
          record = parse_entity_content(actual, element)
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

        def decode_aggregate_accessor(spec, element)
          info = spec[:info]
          base = info.base
          if tagless_for(spec[:entity_ids], spec[:attribute].id, info)
            text = element.text.to_s.strip
            return [] if text.empty?

            if base.entity?
              return text.split(/\s+/).map { |id| pid_from_id_value(id) }
            end

            base_map = scalar_map_for(base)
            return text.split(/\s+/).map do |item|
              decode_scalar(item, base, base_map)
            end
          end
          if base.aggregate?
            raise Expressir::UsageError,
                  "nested aggregates are outside the v1 configured " \
                  "binding (D-04)"
          end

          elems(element).map do |child|
            decode_component_element(base, child)
          end
        end

        def decode_component_element(base, element)
          if base.entity?
            ref = plain_attributes(element)["ref"]
            return pid_from_id_value(ref) if ref

            actual = entity_for_name_or_nil(element.name) || base.entity
            record = parse_entity_content(actual, element)
            register_nested(record)
          else
            decode_scalar(element.text, base,
                          scalar_map_for(base))
          end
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
          when :integer, :real, :number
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
