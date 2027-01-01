# frozen_string_literal: true

require "json"

module Expressir
  module Interop
    # JSON-LD 1.1 context rendering of an EXPRESS schema
    # (docs/_guides/interop/shacl-jsonld.adoc). The context maps the
    # schema's entity, type, enumeration-item and attribute identifiers
    # to IRIs in the same base IRI namespace as Interop::Owl, so
    # instance data, the OWL ontology and the SHACL shapes graph share
    # one vocabulary.
    #
    # Terms that collide with context keywords (`@vocab`, `@id`, ...)
    # or the declared prefixes are left out rather than shadowing the
    # prefix definition; such names already expand into the base IRI
    # through `@vocab` (or, for the prefixes, into the prefix target).
    class JsonLd
      PREFIXES = {
        "owl" => "http://www.w3.org/2002/07/owl#",
        "rdf" => "http://www.w3.org/1999/02/22-rdf-syntax-ns#",
        "rdfs" => "http://www.w3.org/2000/01/rdf-schema#",
        "sh" => "http://www.w3.org/ns/shacl#",
        "xsd" => "http://www.w3.org/2001/XMLSchema#",
      }.freeze

      def self.export(schema, base_iri: nil, pretty: true)
        new(schema, base_iri: base_iri).export(pretty: pretty)
      end

      def self.context(schema, base_iri: nil)
        new(schema, base_iri: base_iri).context
      end

      attr_reader :schema, :base_iri

      def initialize(schema, base_iri: nil)
        @schema = schema
        @base_iri = base_iri || Owl.default_base_iri(schema)
      end

      # The `@context` object: `@vocab` plus the `ex` prefix bound to
      # the schema's base IRI, the standard RDF/SHACL/XSD/OWL
      # prefixes, and one term per entity and attribute identifier.
      # @return [Hash]
      def context
        { "@vocab" => base_iri, "ex" => base_iri }
          .merge(PREFIXES)
          .merge(term_definitions)
      end

      # The full JSON-LD document carrying the context.
      # @return [Hash]
      def document
        { "@context" => context }
      end

      # @return [String] pretty or compact JSON
      def export(pretty: true)
        pretty ? JSON.pretty_generate(document) : JSON.generate(document)
      end

      private

      def term_definitions
        term_names.each_with_object({}) do |name, result|
          next if reserved_term?(name)

          result[name] = "ex:#{name}"
        end
      end

      def term_names
        (entity_names + type_names + enumeration_item_names + attribute_names)
          .uniq.sort
      end

      def entity_names
        Array(schema.entities).filter_map(&:id)
      end

      def type_names
        Array(schema.types).filter_map(&:id)
      end

      def enumeration_item_names
        Array(schema.types).flat_map do |type|
          underlying = type.underlying_type
          next [] unless underlying.is_a?(Model::DataTypes::Enumeration)

          Array(underlying.items).filter_map(&:id)
        end
      end

      def attribute_names
        Array(schema.entities).flat_map do |entity|
          Array(entity.attributes).filter_map(&:id)
        end
      end

      def reserved_term?(name)
        name.to_s.start_with?("@") ||
          name == "ex" ||
          PREFIXES.key?(name.to_s)
      end
    end
  end
end
