# frozen_string_literal: true

module Expressir
  module Interop
    # OWL 2 / RDF Turtle rendering of an EXPRESS schema, in the ifcOWL
    # lineage generalized to arbitrary EXPRESS (docs/_guides/interop/owl-rdf.adoc).
    # Entities become owl:Class with rdfs:subClassOf per supertype;
    # explicit attributes become properties with rdfs:domain/rdfs:range;
    # SELECT becomes an owl:unionOf equivalent class; ENUMERATION items
    # become individuals of the enumeration class.
    #
    # The complete EXPRESS construct scope adds:
    # - SUPERTYPE OF and SUBTYPE_CONSTRAINT supertype expressions as
    #   OWL 2 class axioms (owl:disjointUnionOf for a simple top-level
    #   ONEOF, rdfs:subClassOf with owl:unionOf / owl:intersectionOf /
    #   owl:complementOf class expressions otherwise);
    # - DERIVED attributes as properties annotated
    #   rdfs:comment "EXPRESS DERIVED", owl:FunctionalProperty when
    #   single-valued, and express:expression for the derivation;
    # - INVERSE attributes as properties annotated
    #   rdfs:comment "EXPRESS INVERSE" with owl:inverseOf to the FOR
    #   attribute when the forward property mirrors the domain/range,
    #   and owl:InverseFunctionalProperty when the FOR attribute is
    #   single-valued;
    # - WHERE and UNIQUE rules as deterministic express:WhereRule and
    #   express:UniqueRule annotation nodes; a UNIQUE rule also emits
    #   the OWL 2 owl:hasKey axiom (rule bodies are not translated to
    #   OWL class axioms, a documented expressivity limit);
    # - aggregate bounds (LIST/ARRAY/SET/BAG lower/upper bounds,
    #   uniqueness, ARRAY element optionality and attribute optionality)
    #   as express: annotation properties on the property and on any
    #   defined type whose underlying type is an aggregate.
    #
    # The express: vocabulary lives at https://expressir.org/owl/express#
    # and is declared only when a schema uses one of the new constructs;
    # schemas with none of them render byte-identically to the previous
    # exporter.
    class Owl
      PREFIXES = {
        "owl" => "http://www.w3.org/2002/07/owl#",
        "rdf" => "http://www.w3.org/1999/02/22-rdf-syntax-ns#",
        "rdfs" => "http://www.w3.org/2000/01/rdf-schema#",
        "xsd" => "http://www.w3.org/2001/XMLSchema#",
      }.freeze

      # Fixed vocabulary for EXPRESS-specific annotations and rule nodes.
      VOCAB_PREFIX = "express"
      VOCAB_IRI = "https://expressir.org/owl/express#"
      VOCAB_CLASSES = %w[WhereRule UniqueRule SubtypeConstraint Rule].freeze
      VOCAB_PROPERTIES = %w[
        whereRule uniqueRule subtypeConstraint rule appliesTo attribute
        totalOver ruleId expression source abstract supertypeExpression
        forAttribute aggregateKind lowerBound upperBound unique optional
        elementOptional
      ].freeze

      PRIMITIVE_RANGES = {
        Model::DataTypes::Integer => "xsd:integer",
        Model::DataTypes::Real => "xsd:double",
        Model::DataTypes::Number => "xsd:double",
        Model::DataTypes::String => "xsd:string",
        Model::DataTypes::Boolean => "xsd:boolean",
        Model::DataTypes::Logical => "xsd:boolean",
        Model::DataTypes::Binary => "xsd:hexBinary",
      }.freeze

      AGGREGATE_KINDS = {
        Model::DataTypes::Array => "ARRAY",
        Model::DataTypes::List => "LIST",
        Model::DataTypes::Set => "SET",
        Model::DataTypes::Bag => "BAG",
      }.freeze

      def self.export(schema, base_iri: nil)
        new(schema, base_iri: base_iri).export
      end

      # The shared base IRI rule for the RDF-family exports (OWL, SHACL
      # and JSON-LD): every schema lives under its own expressir.org
      # base so classes, properties and shapes share one namespace.
      def self.default_base_iri(schema)
        "https://expressir.org/owl/#{schema.id}#"
      end

      attr_reader :schema, :base_iri

      def initialize(schema, base_iri: nil)
        @schema = schema
        @base_iri = base_iri || self.class.default_base_iri(schema)
      end

      def export
        @uses_vocabulary = false
        index_nodes
        @explicit_attribute_index = build_explicit_attribute_index
        @forward_functional = build_forward_functional
        @attribute_local_names = build_attribute_local_names
        blocks = [ontology_block]
        Array(schema.types).each { |type| blocks.concat(type_blocks(type)) }
        Array(schema.entities).each { |entity| blocks.concat(entity_blocks(entity)) }
        Array(schema.subtype_constraints).each do |constraint|
          blocks.concat(subtype_constraint_blocks(constraint))
        end
        Array(schema.rules).each do |rule|
          blocks.concat(global_rule_blocks(rule))
        end
        ([prefix_block, ""] + blocks).join("\n")
      end

      private

      def use_vocabulary!
        @uses_vocabulary = true
      end

      def vocab_predicate(name)
        use_vocabulary!
        "#{VOCAB_PREFIX}:#{name}"
      end

      def prefix_block
        prefixes = { "ex" => base_iri }
        prefixes[VOCAB_PREFIX] = VOCAB_IRI if @uses_vocabulary
        prefixes.merge!(PREFIXES)
        prefixes.map { |name, iri| "@prefix #{name}: <#{iri}> ." }.join("\n")
      end

      def index_nodes
        @subtype_constraint_nodes = {}.compare_by_identity
        Array(schema.subtype_constraints).each_with_index do |constraint, index|
          @subtype_constraint_nodes[constraint] =
            "subtype_constraint_#{constraint.id || (index + 1)}"
        end
        @global_rule_nodes = {}.compare_by_identity
        Array(schema.rules).each_with_index do |rule, index|
          @global_rule_nodes[rule] = "rule_#{rule.id || (index + 1)}"
        end
        @entity_constraints = Hash.new { |hash, key| hash[key] = [] }
        Array(schema.subtype_constraints).each do |constraint|
          entity = constraint_entity(constraint)
          @entity_constraints[entity.id.to_s.downcase] << constraint if entity
        end
      end

      def build_explicit_attribute_index
        index = Hash.new { |hash, key| hash[key] = [] }
        Array(schema.entities).each do |entity|
          explicit_attributes(entity).each do |attribute|
            next unless attribute.id

            index[attribute.id.to_s.downcase] << [entity, attribute]
          end
        end
        index
      end

      # Forward attributes that an INVERSE attribute points at through
      # FOR and whose declared type is single-valued. They carry the
      # owl:FunctionalProperty characteristic so the inverse property's
      # owl:InverseFunctionalProperty axiom is grounded in the ontology.
      # Explicit attributes keep the flat ex:<attribute id> IRI for
      # output stability. Derived and inverse attributes also use it
      # unless the identifier is declared more than once in the schema
      # (EXPRESS attribute names are entity-scoped); colliding derived
      # and inverse attributes then get an entity-qualified IRI so they
      # do not merge two properties into one subject.
      def build_attribute_local_names
        names = {}.compare_by_identity
        counts = Hash.new(0)
        used = {}
        pending = []
        Array(schema.entities).each do |entity|
          attribute_items(entity).each do |attribute|
            next unless attribute_declaration?(attribute)

            counts[attribute.id.to_s.downcase] += 1 if attribute.id
            if attribute.instance_of?(Model::Declarations::Attribute)
              names[attribute] = attribute.id.to_s
              used[attribute.id.to_s.downcase] = true
            else
              pending << [entity, attribute]
            end
          end
        end
        pending.each do |entity, attribute|
          id = attribute.id.to_s
          local = if !id.empty? && counts[id.downcase] == 1 && !used[id.downcase]
                    id
                  else
                    unique_local_name("#{entity.id}_#{id}", used)
                  end
          names[attribute] = local
          used[local.downcase] = true
        end
        names
      end

      def unique_local_name(base, used)
        return base unless used[base.downcase]

        suffix = 2
        loop do
          candidate = "#{base}_#{suffix}"
          return candidate unless used[candidate.downcase]

          suffix += 1
        end
      end

      def attribute_local_name(attribute)
        return attribute.id.to_s if attribute.instance_of?(Model::Declarations::Attribute)

        @attribute_local_names.fetch(attribute, attribute.id.to_s)
      end

      def build_forward_functional
        functional = {}.compare_by_identity
        Array(schema.entities).each do |entity|
          attribute_items(entity).each do |attribute|
            next unless attribute.is_a?(Model::Declarations::InverseAttribute)

            target = inverse_target_for(attribute)
            next unless target

            _, forward = target
            next unless aggregate_type(forward.type).nil?

            functional[forward] = true
          end
        end
        functional
      end

      def ontology_block
        predicates = ["a owl:Ontology", "rdfs:label #{quote(schema.id.to_s)}"]
        Array(schema.rules).each do |rule|
          predicates << "#{vocab_predicate('rule')} " \
                        "ex:#{@global_rule_nodes[rule]}"
        end
        Array(schema.subtype_constraints).each do |constraint|
          next if constraint_entity(constraint)

          predicates << "#{vocab_predicate('subtypeConstraint')} " \
                        "ex:#{subtype_constraint_node(constraint)}"
        end
        block(predicates, subject: "<#{base_iri}>")
      end

      def type_blocks(type)
        where_predicates, where_blocks = where_rule_entries(type.id, type.where_rules)
        underlying = type.underlying_type
        blocks = case underlying
                 when Model::DataTypes::Enumeration
                   enumeration_blocks(type.id, underlying, where_predicates)
                 when Model::DataTypes::Select
                   [select_block(type.id, underlying, where_predicates)]
                 else
                   [defined_type_block(type.id, underlying, where_predicates)]
                 end
        blocks + where_blocks
      end

      def enumeration_blocks(name, enumeration, extra_predicates = [])
        values = enumeration_values(enumeration)
        predicates = ["a owl:Class", "rdfs:label #{quote(name.to_s)}"] +
          extra_predicates
        blocks = [block(predicates, subject: "ex:#{name}")]
        values.each do |value|
          blocks << "ex:#{value} a owl:NamedIndividual, ex:#{name} ."
        end
        blocks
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

      def select_block(name, select, extra_predicates = [])
        items = select_items(select).map { |item| "ex:#{item}" }
        predicates = ["a owl:Class",
                      "rdfs:label #{quote(name.to_s)}",
                      "owl:equivalentClass [ a owl:Class ; owl:unionOf ( #{items.join(' ')} ) ]"] +
          extra_predicates
        block(predicates, subject: "ex:#{name}")
      end

      def select_items(select, seen = [])
        return [] if select.nil? || seen.include?(select.object_id)

        seen += [select.object_id]
        names = []
        base_type = resolve_reference(select.based_on)
        if base_type&.underlying_type.is_a?(Model::DataTypes::Select)
          names.concat(select_items(base_type.underlying_type, seen))
        end
        names.concat(Array(select.items).filter_map(&:id))
        names.uniq
      end

      def defined_type_block(name, underlying, extra_predicates = [])
        primitive = PRIMITIVE_RANGES[underlying.class]
        lines = ["a #{primitive ? 'rdfs:Datatype' : 'owl:Class'}",
                 "rdfs:label #{quote(name.to_s)}"]
        lines << if primitive
                   "owl:equivalentClass #{primitive}"
                 elsif underlying.is_a?(Model::References::SimpleReference)
                   "rdfs:subClassOf ex:#{underlying.id}"
                 else
                   "rdfs:subClassOf rdf:List"
                 end
        if AGGREGATE_KINDS.key?(underlying.class)
          lines.concat(aggregate_predicates(underlying, optional: nil))
        end
        lines.concat(extra_predicates)
        block(lines, subject: "ex:#{name}")
      end

      def entity_blocks(entity)
        constraints = @entity_constraints[entity.id.to_s.downcase]
        abstract = entity.abstract || constraints.any?(&:abstract)
        lines = ["a owl:Class", "rdfs:label #{quote(entity.id.to_s)}"]
        supertypes = Array(entity.subtype_of).filter_map { |parent| reference_id(parent) }
        if supertypes.any?
          parents = supertypes.map { |parent| "ex:#{parent}" }
          lines << "rdfs:subClassOf #{parents.join(', ')}"
        end
        lines << "rdfs:comment #{quote('EXPRESS ABSTRACT SUPERTYPE')}" if abstract
        expression = entity.supertype_expression
        if expression
          text = safe_format(expression)
          if text && !text.empty?
            lines << "#{vocab_predicate('supertypeExpression')} #{quote(text)}"
          end
          lines.concat(supertype_axioms(expression))
        end
        constraints.each do |constraint|
          lines << "#{vocab_predicate('subtypeConstraint')} " \
                   "ex:#{subtype_constraint_node(constraint)}"
          lines.concat(subtype_constraint_axioms(constraint))
        end
        where_predicates, rule_blocks = where_rule_entries(entity.id, entity.where_rules)
        lines.concat(where_predicates)
        Array(entity.unique_rules).each_with_index do |rule, index|
          node = "#{entity.id}_unique_#{rule.id || (index + 1)}"
          lines << "#{vocab_predicate('uniqueRule')} ex:#{node}"
          keys = unique_rule_attributes(entity, rule)
          if keys.any?
            lines << "owl:hasKey ( #{keys.map { |key| "ex:#{key}" }.join(' ')} )"
          end
          rule_blocks << unique_rule_block(node, rule, keys)
        end
        blocks = [block(lines, subject: "ex:#{entity.id}")]
        blocks.concat(attribute_blocks(entity))
        blocks.concat(rule_blocks)
        blocks
      end

      def where_rule_entries(owner_id, rules)
        predicates = []
        blocks = []
        Array(rules).each_with_index do |rule, index|
          node = "#{owner_id}_where_#{rule.id || (index + 1)}"
          predicates << "#{vocab_predicate('whereRule')} ex:#{node}"
          blocks << where_rule_block(node, rule)
        end
        [predicates, blocks]
      end

      def where_rule_block(node, rule)
        use_vocabulary!
        predicates = [
          "a #{VOCAB_PREFIX}:WhereRule, owl:NamedIndividual",
          vocab_literal("ruleId", rule.id),
          vocab_expression(rule.expression),
          vocab_source(rule),
        ].compact
        block(predicates, subject: "ex:#{node}")
      end

      def unique_rule_block(node, rule, keys)
        use_vocabulary!
        expression = if keys.any?
                       "#{vocab_predicate('expression')} #{quote(keys.join(', '))}"
                     end
        predicates = [
          "a #{VOCAB_PREFIX}:UniqueRule, owl:NamedIndividual",
          vocab_literal("ruleId", rule.id),
          attribute_annotation(keys),
          expression,
          vocab_source(rule),
        ].compact
        block(predicates, subject: "ex:#{node}")
      end

      def attribute_annotation(keys)
        return nil if keys.empty?

        "#{vocab_predicate('attribute')} #{keys.map { |key| "ex:#{key}" }.join(', ')}"
      end

      def vocab_literal(name, value)
        return nil if value.nil? || value.to_s.empty?

        "#{vocab_predicate(name)} #{quote(value.to_s)}"
      end

      def vocab_expression(expression)
        text = safe_format(expression)
        return nil if text.nil? || text.empty?

        "#{vocab_predicate('expression')} #{quote(text)}"
      end

      def vocab_source(node)
        text = safe_format(node)
        return nil if text.nil? || text.strip.empty?

        "#{vocab_predicate('source')} #{quote(text.strip)}"
      end

      def subtype_constraint_blocks(constraint)
        use_vocabulary!
        node = subtype_constraint_node(constraint)
        predicates = [
          "a #{VOCAB_PREFIX}:SubtypeConstraint, owl:NamedIndividual",
          vocab_literal("ruleId", constraint.id),
        ].compact
        applies = constraint_applies_target(constraint)
        if applies
          predicates << "#{vocab_predicate('appliesTo')} ex:#{applies}"
        end
        if constraint.abstract
          predicates << "#{vocab_predicate('abstract')} #{boolean_literal(true)}"
        end
        total = Array(constraint.total_over).filter_map { |ref| reference_id(ref) }.uniq
        if total.any?
          predicates << "#{vocab_predicate('totalOver')} " \
                        "#{total.map { |id| "ex:#{id}" }.join(', ')}"
        end
        expression = constraint.supertype_expression
        predicates << vocab_expression(expression) if expression
        predicates << vocab_source(constraint)
        [block(predicates.compact, subject: "ex:#{node}")]
      end

      def subtype_constraint_axioms(constraint)
        predicates = []
        total = Array(constraint.total_over).filter_map { |ref| reference_id(ref) }.uniq
        if total.any?
          term = union_terms(total.map { |id| "ex:#{id}" })
          predicates << "rdfs:subClassOf #{term}" if term
        end
        expression = constraint.supertype_expression
        return predicates unless expression

        operands = simple_oneof_operands(expression)
        if operands
          predicates << disjoint_union_predicate(operands)
        else
          term = class_expression(expression)
          predicates << "rdfs:subClassOf #{term}" if term
        end
        predicates
      end

      def global_rule_blocks(rule)
        use_vocabulary!
        node = @global_rule_nodes[rule]
        predicates = [
          "a #{VOCAB_PREFIX}:Rule, owl:NamedIndividual",
          vocab_literal("ruleId", rule.id),
        ].compact
        applies = Array(rule.applies_to).filter_map { |ref| reference_id(ref) }.uniq
        if applies.any?
          predicates << "#{vocab_predicate('appliesTo')} " \
                        "#{applies.map { |id| "ex:#{id}" }.join(', ')}"
        end
        rule_blocks = []
        Array(rule.where_rules).each_with_index do |where, index|
          where_node = "#{node}_where_#{where.id || (index + 1)}"
          predicates << "#{vocab_predicate('whereRule')} ex:#{where_node}"
          rule_blocks << where_rule_block(where_node, where)
        end
        predicates << vocab_source(rule)
        [block(predicates.compact, subject: "ex:#{node}")] + rule_blocks
      end

      def supertype_axioms(expression)
        operands = simple_oneof_operands(expression)
        return [disjoint_union_predicate(operands)] if operands

        term = class_expression(expression)
        term ? ["rdfs:subClassOf #{term}"] : []
      end

      def disjoint_union_predicate(operands)
        terms = operands.map { |operand| "ex:#{reference_id(operand)}" }
        "owl:disjointUnionOf ( #{terms.join(' ')} )"
      end

      def class_expression(expression)
        case expression
        when Model::SupertypeExpressions::BinarySupertypeExpression
          binary_class_expression(expression)
        when Model::SupertypeExpressions::OneofSupertypeExpression
          exact_one_expression(Array(expression.operands))
        else
          id = reference_id(expression)
          id ? "ex:#{id}" : nil
        end
      end

      def binary_class_expression(expression)
        operator = expression.operator.to_s.upcase
        operands = flatten_supertype_expression(expression, operator)
        terms = operands.filter_map { |operand| class_expression(operand) }
        if operator == Model::SupertypeExpressions::BinarySupertypeExpression::AND
          intersection_terms(terms)
        else
          union_terms(terms)
        end
      end

      def flatten_supertype_expression(expression, operator)
        if expression.is_a?(Model::SupertypeExpressions::BinarySupertypeExpression) &&
            expression.operator.to_s.upcase == operator
          return flatten_supertype_expression(expression.operand1, operator) +
              flatten_supertype_expression(expression.operand2, operator)
        end
        [expression]
      end

      def exact_one_expression(operands)
        terms = Array(operands).filter_map { |operand| class_expression(operand) }
        return nil if terms.empty?
        return terms.first if terms.size == 1

        at_least = union_terms(terms)
        at_most = at_most_one_terms(terms)
        not_at_most = "[ a owl:Class ; owl:complementOf #{at_most} ]"
        "[ a owl:Class ; owl:intersectionOf ( #{at_least} #{not_at_most} ) ]"
      end

      def at_most_one_terms(terms)
        overlaps = []
        terms.each_index do |left|
          ((left + 1)...terms.size).each do |right|
            overlaps << intersection_terms([terms[left], terms[right]])
          end
        end
        union_terms(overlaps)
      end

      def union_terms(terms)
        return nil if terms.empty?
        return terms.first if terms.size == 1

        "[ a owl:Class ; owl:unionOf ( #{terms.join(' ')} ) ]"
      end

      def intersection_terms(terms)
        return nil if terms.empty?
        return terms.first if terms.size == 1

        "[ a owl:Class ; owl:intersectionOf ( #{terms.join(' ')} ) ]"
      end

      def simple_oneof_operands(expression)
        return nil unless expression.is_a?(Model::SupertypeExpressions::OneofSupertypeExpression)

        operands = Array(expression.operands)
        return nil if operands.size < 2

        ids = operands.map { |operand| reference_id(operand) }
        return nil if ids.any? { |id| id.nil? || id.empty? }

        operands
      end

      def subtype_constraint_node(constraint)
        @subtype_constraint_nodes[constraint]
      end

      def constraint_entity(constraint)
        id = reference_id(constraint.applies_to)
        return nil unless id

        key = id.to_s.downcase
        Array(schema.entities).find { |entity| entity.id.to_s.downcase == key }
      end

      def constraint_applies_target(constraint)
        entity = constraint_entity(constraint)
        return entity.id if entity

        reference_id(constraint.applies_to)&.to_s
      end

      def attribute_blocks(entity)
        attribute_items(entity).map do |attribute|
          attribute_block(entity, attribute)
        end
      end

      def attribute_items(entity)
        items = []
        Array(entity.attributes).each do |attribute|
          items << attribute if attribute_declaration?(attribute)
        end
        Array(entity.derived_attributes).each do |attribute|
          items << attribute unless items.any? { |item| item.equal?(attribute) }
        end
        Array(entity.inverse_attributes).each do |attribute|
          items << attribute unless items.any? { |item| item.equal?(attribute) }
        end
        items
      end

      def attribute_declaration?(attribute)
        attribute.is_a?(Model::Declarations::Attribute) ||
          attribute.is_a?(Model::Declarations::DerivedAttribute) ||
          attribute.is_a?(Model::Declarations::InverseAttribute)
      end

      def attribute_block(entity, attribute)
        case attribute
        when Model::Declarations::InverseAttribute
          inverse_attribute_block(entity, attribute)
        when Model::Declarations::DerivedAttribute
          derived_attribute_block(entity, attribute)
        when Model::Declarations::Attribute
          explicit_attribute_block(entity, attribute)
        end
      end

      def explicit_attribute_block(entity, attribute)
        characteristics = if @forward_functional[attribute]
                            "owl:FunctionalProperty"
                          end
        lines = ["a #{property_kind(attribute.type)}#{type_characteristics(characteristics)}",
                 "rdfs:domain ex:#{entity.id}",
                 "rdfs:range #{range_for(attribute.type)}"]
        lines << "rdfs:comment #{quote('OPTIONAL')}" if attribute.optional
        aggregate = aggregate_type(attribute.type)
        if aggregate
          optional = attribute.optional ? true : false
          lines.concat(aggregate_predicates(aggregate, optional: optional))
        end
        block(lines, subject: "ex:#{attribute_local_name(attribute)}")
      end

      def derived_attribute_block(entity, attribute)
        aggregate = aggregate_type(attribute.type)
        characteristics = aggregate.nil? ? "owl:FunctionalProperty" : nil
        lines = ["a #{property_kind(attribute.type)}#{type_characteristics(characteristics)}",
                 "rdfs:domain ex:#{entity.id}",
                 "rdfs:range #{range_for(attribute.type)}",
                 "rdfs:comment #{quote('EXPRESS DERIVED')}"]
        lines << vocab_expression(attribute.expression)
        lines.concat(aggregate_predicates(aggregate, optional: nil)) if aggregate
        block(lines.compact, subject: "ex:#{attribute_local_name(attribute)}")
      end

      def inverse_attribute_block(entity, attribute)
        aggregate = aggregate_type(attribute.type)
        element = aggregate ? aggregate.base_type : attribute.type
        target = resolve_for_attribute(element, attribute)
        compatible = target && inverse_compatible?(entity, element, target)
        forward_scalar = compatible && aggregate_type(target.last.type).nil?
        characteristics = []
        characteristics << "owl:FunctionalProperty" if aggregate.nil?
        if forward_scalar
          characteristics << "owl:InverseFunctionalProperty"
        end
        lines = ["a #{property_kind(element)}#{type_characteristics(*characteristics)}",
                 "rdfs:domain ex:#{entity.id}",
                 "rdfs:range #{range_for(element)}"]
        if forward_scalar
          lines << inverse_link(entity, element, target)
        end
        lines << "rdfs:comment #{quote('EXPRESS INVERSE')}"
        for_id = reference_id(attribute.expression)
        if for_id
          lines << "#{vocab_predicate('forAttribute')} #{quote(for_id.to_s)}"
        end
        lines.concat(aggregate_predicates(aggregate, optional: nil)) if aggregate
        block(lines, subject: "ex:#{attribute_local_name(attribute)}")
      end

      def inverse_target_for(attribute)
        aggregate = aggregate_type(attribute.type)
        element = aggregate ? aggregate.base_type : attribute.type
        resolve_for_attribute(element, attribute)
      end

      def inverse_link(entity, element, target)
        _, forward = target
        if exact_inverse?(entity, element, target)
          "owl:inverseOf ex:#{forward.id}"
        else
          "rdfs:subPropertyOf [ owl:inverseOf ex:#{forward.id} ]"
        end
      end

      def type_characteristics(*characteristics)
        list = characteristics.compact
        list.empty? ? "" : ", #{list.join(', ')}"
      end

      def resolve_for_attribute(element, attribute)
        for_id = reference_id(attribute.expression)
        return nil if for_id.nil? || for_id.to_s.empty?

        candidates = @explicit_attribute_index.fetch(for_id.to_s.downcase, [])
        return nil if candidates.empty?

        element_id = reference_id(element).to_s.downcase
        candidates.find { |owner, _| owner.id.to_s.downcase == element_id } ||
          candidates.first
      end

      def exact_inverse?(entity, element, target)
        owner, forward = target
        element_id = reference_id(element)
        target_type_id = reference_id(forward.type)
        return false if element_id.nil? || target_type_id.nil?

        owner.id.to_s.downcase == element_id.to_s.downcase &&
          target_type_id.to_s.downcase == entity.id.to_s.downcase
      end

      # The inverse property is type-compatible with the forward
      # attribute when its domain (the declaring entity) is the
      # forward range or a subtype of it, and its range (the inverse
      # element type) is related to the forward domain entity.
      def inverse_compatible?(entity, element, target)
        owner, forward = target
        target_type_id = reference_id(forward.type)
        element_id = reference_id(element)
        return false if target_type_id.nil? || element_id.nil? || entity.id.nil?

        entity_is_subtype_or_same?(entity, target_type_id) &&
          entity_types_related?(owner, element_id)
      end

      def entity_is_subtype_or_same?(entity, ancestor_id)
        key = ancestor_id.to_s.downcase
        return true if entity.id.to_s.downcase == key

        Array(entity.supertype_closure).any? do |supertype|
          supertype.id.to_s.downcase == key
        end
      end

      def entity_types_related?(owner, other_id)
        return true if owner.id.to_s.downcase == other_id.to_s.downcase

        entity_is_subtype_or_same?(owner, other_id) ||
          other_entity_subtype_of?(other_id, owner)
      end

      def other_entity_subtype_of?(entity_id, owner)
        key = entity_id.to_s.downcase
        other = Array(schema.entities).find { |entity| entity.id.to_s.downcase == key }
        other ? entity_is_subtype_or_same?(other, owner.id) : false
      end

      def aggregate_predicates(aggregate, optional:)
        kind = AGGREGATE_KINDS.fetch(aggregate.class, "LIST")
        predicates = ["#{vocab_predicate('aggregateKind')} #{quote(kind)}"]
        lower = bound_literal(aggregate.bound1)
        upper = bound_literal(aggregate.bound2)
        predicates << "#{vocab_predicate('lowerBound')} #{lower}" if lower
        predicates << "#{vocab_predicate('upperBound')} #{upper}" if upper
        unique = aggregate_unique?(aggregate, kind)
        predicates << "#{vocab_predicate('unique')} #{boolean_literal(unique)}"
        if kind == "ARRAY"
          element_optional = aggregate.optional ? true : false
          predicates << "#{vocab_predicate('elementOptional')} " \
                        "#{boolean_literal(element_optional)}"
        end
        unless optional.nil?
          predicates << "#{vocab_predicate('optional')} #{boolean_literal(optional)}"
        end
        predicates
      end

      def aggregate_unique?(aggregate, kind)
        case kind
        when "SET" then true
        when "BAG" then false
        else aggregate.unique ? true : false
        end
      end

      def bound_literal(bound)
        case bound
        when nil
          nil
        when Model::Literals::Integer
          "\"#{bound.value.to_i}\"^^xsd:nonNegativeInteger"
        when Model::References::SimpleReference
          return quote("?") if bound.id == "?"

          text = safe_format(bound)
          text = bound.id if (text.nil? || text.empty?) && bound.id
          text && !text.empty? ? quote(text) : nil
        else
          text = safe_format(bound)
          text && !text.empty? ? quote(text) : nil
        end
      end

      def boolean_literal(value)
        "\"#{value ? 'true' : 'false'}\"^^xsd:boolean"
      end

      def unique_rule_attributes(entity, rule)
        Array(rule.attributes).filter_map do |ref|
          unique_attribute_name(entity, ref)
        end.uniq
      end

      def unique_attribute_name(entity, ref)
        id, scope = unique_attribute_scope(ref)
        return nil if id.nil? || id.to_s.empty?

        found = find_attribute_declaration(scope || entity, id,
                                           include_supertypes: true)
        attribute_iri_name(found, id)
      end

      def unique_attribute_scope(ref)
        case ref
        when Model::References::AttributeReference
          qualifier = qualified_entity_id(ref)
          [reference_id(ref.attribute),
           qualifier ? find_entity(qualifier) : nil]
        else
          [reference_id(ref), nil]
        end
      end

      def attribute_iri_name(found, fallback)
        found ? attribute_local_name(found.last) : fallback.to_s
      end

      def qualified_entity_id(ref)
        group = ref.ref
        case group
        when Model::References::GroupReference
          reference_id(group.entity)
        when Model::References::SimpleReference
          group.id unless group.id.to_s.casecmp("SELF").zero?
        end
      end

      def find_attribute_declaration(entity, id, include_supertypes: false)
        return nil unless entity && id

        key = id.to_s.downcase
        candidates = [entity]
        candidates.concat(Array(entity.supertype_closure)) if include_supertypes
        candidates.each do |owner|
          attribute_items(owner).each do |attribute|
            next unless attribute_declaration?(attribute) && attribute.id
            return [owner, attribute] if attribute.id.to_s.downcase == key
          end
        end
        nil
      end

      def find_entity(id)
        return nil if id.nil?

        key = id.to_s.downcase
        Array(schema.entities).find { |entity| entity.id.to_s.downcase == key }
      end

      def property_kind(type)
        object_property?(type) ? "owl:ObjectProperty" : "owl:DatatypeProperty"
      end

      def object_property?(type, seen = [])
        case type
        when Model::DataTypes::List, Model::DataTypes::Array,
             Model::DataTypes::Set, Model::DataTypes::Bag,
             Model::DataTypes::Select, Model::DataTypes::Enumeration
          true
        when Model::References::SimpleReference
          return false if seen.include?(type.id)

          target = resolve_reference(type)
          case target
          when Model::Declarations::Entity then true
          when Model::Declarations::Type
            object_property?(target.underlying_type, seen + [type.id])
          else false
          end
        else false
        end
      end

      def aggregate_type(type, seen = [])
        case type
        when Model::DataTypes::List, Model::DataTypes::Array,
             Model::DataTypes::Set, Model::DataTypes::Bag
          type
        when Model::References::SimpleReference
          return nil if seen.include?(type.id)

          target = resolve_reference(type)
          return nil unless target.is_a?(Model::Declarations::Type)

          aggregate_type(target.underlying_type, seen + [type.id])
        end
      end

      def range_for(type)
        case type
        when Model::DataTypes::List, Model::DataTypes::Array,
             Model::DataTypes::Set, Model::DataTypes::Bag
          "rdf:List"
        when Model::DataTypes::Enumeration, Model::DataTypes::Select
          "rdfs:Resource"
        when Model::References::SimpleReference
          "ex:#{type.id}"
        else
          PRIMITIVE_RANGES[type.class] || "rdfs:Resource"
        end
      end

      def resolve_reference(reference)
        id = reference_id(reference)
        return nil unless id

        schema.find(id)
      rescue StandardError
        nil
      end

      def reference_id(reference)
        case reference
        when String
          reference
        when Model::References::SimpleReference
          reference.id
        when Model::References::AttributeReference
          reference_id(reference.attribute)
        when Model::Literals::Integer
          reference.value.to_s
        end
      end

      def safe_format(node)
        return nil if node.nil?

        text = begin
          Expressir::Express::Formatter.format(node)
        rescue StandardError
          nil
        end
        text = text.join("\n") if text.is_a?(Array)
        text = text.to_s unless text.nil?
        text.nil? || text.empty? ? nil : text
      end

      def explicit_attributes(entity)
        Array(entity.attributes)
          .select { |attribute| attribute.instance_of?(Model::Declarations::Attribute) }
      end

      def block(predicates, subject: nil)
        head = subject ? "#{subject} #{predicates.first}" : predicates.first
        rest = predicates.drop(1).map { |line| "    #{line}" }
        "#{([head] + rest).join(" ;\n")} ."
      end

      def quote(text)
        JSON.generate(text)
      end
    end
  end
end
