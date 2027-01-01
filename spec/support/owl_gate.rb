# frozen_string_literal: true

module Expressir
  # Deterministic syntax and structural gate for Interop::Owl Turtle
  # output. The Turtle reader in spec/support/turtle_parser.rb is the
  # syntax gate; this module adds the OWL 2 structural rules the
  # exporter's contract relies on: fixed prefixes, one ontology header,
  # closed express: vocabulary, well-formed property axioms and
  # characteristics, resolved rule-node links and no orphan rule nodes.
  #
  # Raises Expressir::OwlGate::Violation with every violation found.
  module OwlGate
    class Violation < StandardError; end

    REQUIRED_PREFIXES = {
      "owl" => "http://www.w3.org/2002/07/owl#",
      "rdf" => "http://www.w3.org/1999/02/22-rdf-syntax-ns#",
      "rdfs" => "http://www.w3.org/2000/01/rdf-schema#",
      "xsd" => "http://www.w3.org/2001/XMLSchema#",
    }.freeze
    VOCAB_PREFIX = "express"
    VOCAB_IRI = "https://expressir.org/owl/express#"
    VOCAB_CLASSES = %w[WhereRule UniqueRule SubtypeConstraint Rule].freeze
    VOCAB_PROPERTIES = %w[
      whereRule uniqueRule subtypeConstraint rule appliesTo attribute
      totalOver ruleId expression source abstract supertypeExpression
      forAttribute aggregateKind lowerBound upperBound unique optional
      elementOptional
    ].freeze
    PROPERTY_TYPES = %w[owl:ObjectProperty owl:DatatypeProperty].freeze
    CHARACTERISTICS = %w[
      owl:FunctionalProperty owl:InverseFunctionalProperty
    ].freeze
    RULE_NODE_LINKS = {
      "express:WhereRule" => "express:whereRule",
      "express:UniqueRule" => "express:uniqueRule",
      "express:SubtypeConstraint" => "express:subtypeConstraint",
      "express:Rule" => "express:rule",
    }.freeze

    module_function

    def parse_and_validate(turtle)
      raise Violation, "empty Turtle document" if turtle.to_s.strip.empty?

      document = Expressir::Turtle.parse(turtle)
      validate(document)
      document
    end

    def validate(document)
      errors = []
      errors.concat(prefix_errors(document))
      errors.concat(ontology_errors(document))
      errors.concat(vocabulary_errors(document))
      errors.concat(property_errors(document))
      errors.concat(class_errors(document))
      errors.concat(link_errors(document))
      unless errors.empty?
        raise Violation, "#{errors.size} violation(s): #{errors.join('; ')}"
      end

      document
    end

    def prefix_errors(document)
      errors = []
      REQUIRED_PREFIXES.each do |name, iri|
        next if document.prefixes[name] == iri

        errors << "prefix #{name} must be <#{iri}> (got #{document.prefixes[name].inspect})"
      end
      ex = document.prefixes["ex"]
      errors << "prefix ex is required" if ex.nil? || ex.empty?
      if vocabulary_used?(document)
        unless document.prefixes[VOCAB_PREFIX] == VOCAB_IRI
          errors << "express: terms require @prefix #{VOCAB_PREFIX}: <#{VOCAB_IRI}>"
        end
      elsif document.prefixes.key?(VOCAB_PREFIX)
        errors << "express prefix declared but no express vocabulary term is used"
      end
      errors
    end

    def vocabulary_used?(document)
      document.triples.any? do |subject, predicate, object|
        vocabulary_term?(subject) || vocabulary_term?(predicate) ||
          vocabulary_term?(object)
      end
    end

    def vocabulary_term?(term)
      case term
      when String then term.start_with?("#{VOCAB_PREFIX}:")
      when Expressir::Turtle::Collection
        term.items.any? { |item| vocabulary_term?(item) }
      else false
      end
    end

    def ontology_errors(document)
      ontologies = document.subjects("a", "owl:Ontology")
      return ["expected exactly one owl:Ontology, got #{ontologies.size}"] unless ontologies.size == 1

      subject = ontologies.first
      unless subject.is_a?(String) && subject.start_with?("http")
        return ["owl:Ontology subject must be an IRI, got #{subject.inspect}"]
      end

      []
    end

    def vocabulary_errors(document)
      errors = []
      document.triples.each do |subject, predicate, object|
        if vocabulary_term?(subject)
          errors << "express vocabulary term in subject position: #{subject}"
        end
        if predicate.start_with?("#{VOCAB_PREFIX}:") &&
            !VOCAB_PROPERTIES.include?(predicate.delete_prefix("#{VOCAB_PREFIX}:"))
          errors << "unknown express annotation predicate #{predicate}"
        end
        next unless predicate == "a" && object.is_a?(String) &&
          object.start_with?("#{VOCAB_PREFIX}:")

        unless VOCAB_CLASSES.include?(object.delete_prefix("#{VOCAB_PREFIX}:"))
          errors << "unknown express class #{object}"
        end
      end
      errors
    end

    def property_errors(document)
      errors = []
      properties = property_subjects(document)
      document.triples.each do |subject, predicate, object|
        next unless predicate == "a" && PROPERTY_TYPES.include?(object)
        next if reliable_subject?(subject)

        errors << "property subject must be an IRI or blank node: #{subject.inspect}"
      end
      properties.each do |property|
        types = document.objects(property, "a")
        if types.include?("owl:ObjectProperty") &&
            types.include?("owl:DatatypeProperty") &&
            document.objects(property, "rdfs:domain").uniq.size <= 1
          errors << "#{property} typed as both ObjectProperty and DatatypeProperty"
        end
        domains = document.objects(property, "rdfs:domain")
        ranges = document.objects(property, "rdfs:range")
        # EXPRESS attribute names are entity-scoped while the flat ex:
        # property namespace is shared; same-named explicit attributes
        # can therefore contribute several domain/range axioms.
        errors << "#{property} must have at least one rdfs:domain" if domains.empty?
        errors << "#{property} must have at least one rdfs:range" if ranges.empty?
        domains.each do |domain|
          unless domain.is_a?(String) && domain.start_with?("ex:")
            errors << "#{property} rdfs:domain must be an ex: class (#{domain.inspect})"
          end
        end
      end
      document.triples.each do |subject, predicate, object|
        if predicate == "a" && CHARACTERISTICS.include?(object) &&
            !properties.include?(subject)
          errors << "#{subject} is #{object} but not an ObjectProperty/DatatypeProperty"
        end
      end
      errors
    end

    def reliable_subject?(subject)
      subject.is_a?(String) || subject.is_a?(Expressir::Turtle::BlankNode)
    end

    def property_subjects(document)
      PROPERTY_TYPES.flat_map { |type| document.subjects("a", type) }.uniq
    end

    def class_errors(document)
      errors = []
      document.triples.each do |subject, predicate, object|
        next unless predicate == "a" && object.is_a?(String) && object.include?(":")

        next if allowed_type_object?(object)
        next if object.start_with?("ex:")

        errors << "#{subject} has unsupported rdf:type #{object}"
      end
      Array(document.subjects("a", "owl:Class")).each do |subject|
        next unless subject.is_a?(String) && subject.start_with?("ex:")

        labels = document.objects(subject, "rdfs:label")
        errors << "#{subject} class has #{labels.size} rdfs:label (expected 1)" unless labels.size == 1
      end
      document.triples.each do |subject, predicate, object|
        case predicate
        when "owl:disjointUnionOf", "owl:unionOf", "owl:intersectionOf"
          unless object.is_a?(Expressir::Turtle::Collection)
            errors << "#{subject} #{predicate} must be an RDF collection"
            next
          end
          if predicate == "owl:disjointUnionOf"
            if object.items.size < 2
              errors << "#{subject} owl:disjointUnionOf needs at least 2 classes"
            end
            object.items.each do |item|
              unless item.is_a?(String) && item.start_with?("ex:")
                errors << "#{subject} owl:disjointUnionOf item must be an ex: class (#{item.inspect})"
              end
            end
          elsif object.items.empty? &&
              !empty_extensible_select_union?(document, subject, predicate)
            errors << "#{subject} #{predicate} must be a non-empty RDF collection"
          end
        when "rdfs:subClassOf"
          unless object.is_a?(Expressir::Turtle::BlankNode) ||
              (object.is_a?(String) && (object.start_with?("ex:") || object == "rdf:List"))
            errors << "#{subject} rdfs:subClassOf must be an ex: class, rdf:List or class expression (#{object.inspect})"
          end
        end
      end
      errors
    end

    # An extensible SELECT declared without items (`EXTENSIBLE
    # GENERIC_ENTITY SELECT;`) has always been emitted as an empty
    # owl:unionOf equivalent-class expression; accept that one shape.
    def empty_extensible_select_union?(document, subject, predicate)
      return false unless predicate == "owl:unionOf"
      return false unless subject.is_a?(Expressir::Turtle::BlankNode)

      document.triples.any? do |_, pred, object|
        pred == "owl:equivalentClass" &&
          object.is_a?(Expressir::Turtle::BlankNode) &&
          object.id == subject.id
      end
    end

    def allowed_type_object?(object)
      return true if PROPERTY_TYPES.include?(object)
      return true if CHARACTERISTICS.include?(object)
      return true if object.start_with?("#{VOCAB_PREFIX}:") &&
        VOCAB_CLASSES.include?(object.delete_prefix("#{VOCAB_PREFIX}:"))

      %w[
        owl:Ontology owl:Class owl:NamedIndividual rdfs:Datatype
      ].include?(object)
    end

    def link_errors(document)
      errors = []
      properties = property_subjects(document)
      annotated_attributes = document.triples.filter_map do |_, predicate, object|
        object if predicate == "express:attribute" && object.is_a?(String)
      end
      document.triples.each do |subject, predicate, object|
        case predicate
        when "owl:hasKey"
          errors << "#{subject} owl:hasKey subject must be an owl:Class" unless
            document.objects(subject, "a").include?("owl:Class")
          unless object.is_a?(Expressir::Turtle::Collection) && object.items.any?
            errors << "#{subject} owl:hasKey must be a non-empty RDF collection"
            next
          end
          object.items.each do |item|
            next if properties.include?(item)
            # A UNIQUE key may name an inherited or foreign attribute
            # that the single-schema export does not declare locally;
            # the rule node's express:attribute axiom names it.
            next if annotated_attributes.include?(item)

            errors << "#{subject} owl:hasKey member #{item.inspect} is not a property"
          end
        when "owl:inverseOf"
          next if subject.is_a?(Expressir::Turtle::BlankNode)

          errors << "#{subject} owl:inverseOf subject #{subject} is not a property" unless
            properties.include?(subject)
          unless properties.include?(object)
            errors << "#{subject} owl:inverseOf target #{object.inspect} is not a property"
          end
        when "rdfs:subPropertyOf"
          errors << "#{subject} rdfs:subPropertyOf subject #{subject} is not a property" unless
            properties.include?(subject)
          validate_inverse_property_expression(document, subject, object, properties, errors)
        when "express:whereRule", "express:uniqueRule",
             "express:subtypeConstraint", "express:rule"
          expected_type = rule_class_for(predicate)
          unless object.is_a?(String) && object.start_with?("ex:")
            errors << "#{subject} #{predicate} target must be an ex: IRI (#{object.inspect})"
            next
          end
          types = document.objects(object, "a")
          unless types.include?(expected_type)
            errors << "#{subject} #{predicate} target #{object} is not a #{expected_type}"
          end
        when "express:attribute", "express:totalOver", "express:appliesTo"
          unless object.is_a?(String) && object.start_with?("ex:")
            errors << "#{subject} #{predicate} value must be an ex: IRI (#{object.inspect})"
          end
        end
      end
      errors.concat(orphan_rule_errors(document))
      errors
    end

    def rule_class_for(predicate)
      {
        "express:whereRule" => "express:WhereRule",
        "express:uniqueRule" => "express:UniqueRule",
        "express:subtypeConstraint" => "express:SubtypeConstraint",
        "express:rule" => "express:Rule",
      }[predicate]
    end

    def validate_inverse_property_expression(document, subject, object, properties, errors)
      return if properties.include?(object)
      return if object.is_a?(String) && object.start_with?("ex:")

      unless object.is_a?(Expressir::Turtle::BlankNode)
        errors << "#{subject} rdfs:subPropertyOf target #{object.inspect} is not a property expression"
        return
      end
      predicates = document.triples_for(object.id).map { |_, predicate, _| predicate }
      unless predicates == ["owl:inverseOf"]
        errors << "#{subject} rdfs:subPropertyOf property expression must be owl:inverseOf only"
        return
      end
      target = document.object(object.id, "owl:inverseOf")
      unless properties.include?(target)
        errors << "#{subject} inverse property expression target #{target.inspect} is not a property"
      end
    end

    def orphan_rule_errors(document)
      errors = []
      RULE_NODE_LINKS.each do |node_type, link_predicate|
        document.subjects("a", node_type).each do |node|
          linked = document.triples.any? do |_, predicate, object|
            predicate == link_predicate && object == node
          end
          errors << "orphan #{node_type} node #{node}" unless linked
        end
      end
      errors
    end
  end
end
