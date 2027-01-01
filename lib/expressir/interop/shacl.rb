# frozen_string_literal: true

require "json"

module Expressir
  module Interop
    # W3C SHACL 1.0 shapes-graph rendering of an EXPRESS schema
    # (docs/_guides/interop/shacl-jsonld.adoc). The shapes target the
    # same class and property IRIs as Interop::Owl, so one instance
    # graph can be validated against the shapes, reasoned over by the
    # OWL ontology and consumed through the JsonLd context.
    #
    # Mapping decisions:
    # - each entity becomes a `sh:NodeShape` with `sh:targetClass
    #   ex:<entity>`; each supertype adds `sh:node ex:<supertype>Shape`
    #   so subtype instances inherit supertype constraints even
    #   without RDFS subclass inference;
    # - each EXPLICIT attribute becomes a property shape with
    #   `sh:path ex:<attribute>`, a range constraint (`sh:datatype`
    #   for primitives and defined types over primitives, `sh:class`
    #   for entities, `sh:in` for enumerations, `sh:or` for SELECT)
    #   and `sh:minCount`/`sh:maxCount` from OPTIONAL and aggregate
    #   bounds; OPTIONAL also carries `rdfs:comment "OPTIONAL"`;
    # - each INVERSE attribute becomes a property shape with
    #   `sh:path [ sh:inversePath ex:<FOR attribute> ]`,
    #   `rdfs:comment "EXPRESS INVERSE"` and bounds from its type;
    # - each DERIVED attribute is annotated `rdfs:comment "EXPRESS
    #   DERIVED"` and is never required (minCount 0);
    # - `ABSTRACT` entities carry `rdfs:comment "EXPRESS ABSTRACT
    #   SUPERTYPE"`, matching the OWL exporter;
    # - aggregate attributes apply the declared bounds to the
    #   property and constrain the member values (a nested aggregate
    #   member maps to `sh:class rdf:List`, matching the OWL
    #   `rdfs:range rdf:List` decision).
    #
    # Not exported: WHERE and UNIQUE rule bodies, subtype constraint
    # expressions, aggregate ordering/uniqueness flags, and the
    # EXPRESS UNKNOWN value domain distinct from xsd:boolean.
    class Shacl
      PREFIXES = {
        "rdf" => "http://www.w3.org/1999/02/22-rdf-syntax-ns#",
        "rdfs" => "http://www.w3.org/2000/01/rdf-schema#",
        "sh" => "http://www.w3.org/ns/shacl#",
        "xsd" => "http://www.w3.org/2001/XMLSchema#",
      }.freeze

      # Reuse the OWL exporter's primitive mapping so both exports agree
      # on the XSD datatype of every EXPRESS primitive.
      PRIMITIVE_RANGES = Owl::PRIMITIVE_RANGES
      INDENT = "    "

      def self.export(schema, base_iri: nil)
        new(schema, base_iri: base_iri).export
      end

      def self.export_jsonld(schema, base_iri: nil, pretty: true)
        new(schema, base_iri: base_iri).export_jsonld(pretty: pretty)
      end

      def self.export_context(schema, base_iri: nil, pretty: true)
        JsonLd.export(schema, base_iri: base_iri, pretty: pretty)
      end

      attr_reader :schema, :base_iri

      def initialize(schema, base_iri: nil)
        @schema = schema
        @base_iri = base_iri || Owl.default_base_iri(schema)
      end

      # @return [String] SHACL shapes graph in Turtle
      def export
        blocks = shape_definitions.map { |shape| shape_turtle(shape) }
        ([prefix_block, ""] + blocks).join("\n")
      end

      # @return [String] the same shapes graph serialized as JSON-LD
      def export_jsonld(pretty: true)
        document = {
          "@context" => { "ex" => base_iri }.merge(PREFIXES),
          "@graph" => shape_definitions.map { |shape| jsonld_shape(shape) },
        }
        pretty ? JSON.pretty_generate(document) : JSON.generate(document)
      end

      # @return [String] JSON-LD `@context` document (Interop::JsonLd)
      def export_context(pretty: true)
        JsonLd.export(schema, base_iri: base_iri, pretty: pretty)
      end

      private

      def prefix_block
        prefixes = { "ex" => base_iri }.merge(PREFIXES)
        prefixes.map { |name, iri| "@prefix #{name}: <#{iri}> ." }.join("\n")
      end

      def shape_definitions
        @shape_definitions ||= Array(schema.entities).map do |entity|
          shape_for(entity)
        end
      end

      def shape_for(entity)
        {
          id: "#{entity.id}Shape",
          entity: entity.id,
          abstract: entity.abstract ? true : false,
          supertypes: Array(entity.subtype_of).filter_map { |ref| ref_id(ref) },
          properties: Array(entity.attributes).filter_map do |attribute|
            property_shape(attribute)
          end,
        }
      end

      def ref_id(reference)
        reference.respond_to?(:id) ? reference.id : reference
      end

      def property_shape(attribute)
        case attribute
        when Model::Declarations::InverseAttribute
          inverse_shape(attribute)
        when Model::Declarations::DerivedAttribute
          derived_shape(attribute)
        when Model::Declarations::Attribute
          explicit_shape(attribute)
        end
      end

      def explicit_shape(attribute)
        comments = []
        comments << "OPTIONAL" if attribute.optional
        {
          path: { kind: :direct, id: attribute.id },
          constraints: value_constraints(attribute.type),
          **bounds_for(attribute.type, optional: attribute.optional),
          comments: comments,
        }
      end

      def inverse_shape(attribute)
        for_reference = attribute.expression
        path = if for_reference.respond_to?(:id) && for_reference.id
                 { kind: :inverse, id: for_reference.id }
               else
                 { kind: :direct, id: attribute.id }
               end
        {
          path: path,
          constraints: value_constraints(attribute.type),
          **bounds_for(attribute.type, optional: false),
          comments: ["EXPRESS INVERSE"],
        }
      end

      def derived_shape(attribute)
        {
          path: { kind: :direct, id: attribute.id },
          constraints: value_constraints(attribute.type),
          **bounds_for(attribute.type, optional: true),
          comments: ["EXPRESS DERIVED"],
        }
      end

      # Cardinality from OPTIONAL and aggregate bounds:
      # - scalar: required -> 1..1, OPTIONAL -> 0..1;
      # - aggregate: lower bound (0 when absent) .. upper bound
      #   (unbounded when the upper bound is not a literal integer);
      #   an OPTIONAL aggregate lowers the minimum to 0.
      def bounds_for(type, optional:)
        aggregate = aggregate_type(type)
        return { min_count: optional ? 0 : 1, max_count: 1 } unless aggregate

        lower = bound_value(aggregate.bound1)
        upper = bound_value(aggregate.bound2)
        {
          min_count: optional ? 0 : (lower || 0),
          max_count: upper,
        }
      end

      def value_constraints(type)
        aggregate = aggregate_type(type)
        return element_constraints(aggregate.base_type) if aggregate

        type_constraints(type)
      end

      def element_constraints(type)
        return [{ kind: :class, value: "rdf:List" }] if aggregate_type(type)

        type_constraints(type)
      end

      def type_constraints(type, seen = [])
        case type
        when Model::DataTypes::Enumeration
          enumeration_constraints(type)
        when Model::DataTypes::Select
          select_constraints(type)
        when Model::DataTypes::List, Model::DataTypes::Array,
             Model::DataTypes::Set, Model::DataTypes::Bag
          [{ kind: :class, value: "rdf:List" }]
        when Model::References::SimpleReference
          reference_constraints(type, seen)
        else
          primitive_constraints(type)
        end
      end

      def primitive_constraints(type)
        range = PRIMITIVE_RANGES[type.class]
        range ? [{ kind: :datatype, value: range }] : []
      end

      def reference_constraints(reference, seen)
        id = reference.id
        return [] unless id

        target = resolve_reference(reference)
        case target
        when Model::Declarations::Entity
          [{ kind: :class, value: "ex:#{target.id}" }]
        when Model::Declarations::Type
          if seen.include?(id)
            [{ kind: :class, value: "ex:#{target.id}" }]
          else
            type_constraints(target.underlying_type, seen + [id])
          end
        else
          [{ kind: :class, value: "ex:#{id}" }]
        end
      end

      def enumeration_constraints(enumeration)
        values = enumeration_values(enumeration)
        return [{ kind: :datatype, value: "xsd:string" }] if values.empty?

        [{ kind: :datatype, value: "xsd:string" },
         { kind: :in, values: values }]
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
        values.uniq.map(&:to_s)
      end

      def select_constraints(select)
        branches = select_branches(select)
        return [] if branches.empty?
        return branches.first if branches.size == 1

        [{ kind: :or, branches: branches }]
      end

      def select_branches(select, seen = [])
        return [] if select.nil? || seen.include?(select.object_id)

        seen += [select.object_id]
        branches = []
        base_type = resolve_reference(select.based_on)
        if base_type&.underlying_type.is_a?(Model::DataTypes::Select)
          branches.concat(select_branches(base_type.underlying_type, seen))
        end
        Array(select.items).each do |item|
          name = item.respond_to?(:id) ? item.id : nil
          next unless name

          branches.concat(member_branches(name, seen))
        end
        branches.uniq
      end

      def member_branches(name, seen)
        target = resolve_name(name)
        case target
        when Model::Declarations::Entity
          [[{ kind: :class, value: "ex:#{target.id}" }]]
        when Model::Declarations::Type
          underlying = target.underlying_type
          return select_branches(underlying, seen) if underlying.is_a?(Model::DataTypes::Select)

          constraints = type_constraints(underlying)
          constraints.empty? ? [] : [constraints]
        else
          [[{ kind: :class, value: "ex:#{name}" }]]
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

      def bound_value(bound)
        return nil unless bound.is_a?(Model::Literals::Integer)

        bound.value.to_i
      end

      def resolve_reference(reference)
        return nil unless reference.respond_to?(:id) && reference.id

        schema.find(reference.id)
      rescue StandardError
        nil
      end

      def resolve_name(name)
        schema.find(name)
      rescue StandardError
        nil
      end

      # ---- Turtle rendering ----

      def shape_turtle(shape)
        predicates = ["a sh:NodeShape", "sh:targetClass ex:#{shape[:entity]}"]
        if shape[:abstract]
          predicates << "rdfs:comment #{quote('EXPRESS ABSTRACT SUPERTYPE')}"
        end
        shape[:supertypes].each do |parent|
          predicates << "sh:node ex:#{parent}Shape"
        end
        shape[:properties].each do |property|
          predicates << "sh:property #{property_node_turtle(property)}"
        end
        lines = ["ex:#{shape[:id]} #{predicates.first}"]
        predicates.drop(1).each { |predicate| lines << "#{INDENT}#{predicate}" }
        "#{lines.join(" ;\n")} ."
      end

      def property_node_turtle(property)
        lines = property_lines(property)
        inner = lines.map { |line| "#{INDENT * 2}#{line}" }.join(" ;\n")
        "[\n#{inner}\n#{INDENT}]"
      end

      def property_lines(property)
        lines = ["sh:path #{path_turtle(property[:path])}"]
        property[:constraints].each do |constraint|
          lines.concat(constraint_lines(constraint))
        end
        lines << "sh:minCount #{property[:min_count]}" if property[:min_count]
        lines << "sh:maxCount #{property[:max_count]}" if property[:max_count]
        property[:comments].each { |comment| lines << "rdfs:comment #{quote(comment)}" }
        lines
      end

      def path_turtle(path)
        if path[:kind] == :inverse
          "[ sh:inversePath ex:#{path[:id]} ]"
        else
          "ex:#{path[:id]}"
        end
      end

      def constraint_lines(constraint)
        case constraint[:kind]
        when :datatype
          ["sh:datatype #{constraint[:value]}"]
        when :class
          ["sh:class #{constraint[:value]}"]
        when :in
          values = constraint[:values].map { |value| quote(value) }.join(" ")
          ["sh:in ( #{values} )"]
        when :or
          [or_turtle(constraint[:branches])]
        else
          []
        end
      end

      def or_turtle(branches)
        entries = branches.map do |branch|
          "#{INDENT * 3}[ #{branch_turtle(branch)} ]"
        end
        "sh:or (\n#{entries.join("\n")}\n#{INDENT * 2})"
      end

      def branch_turtle(branch)
        branch.flat_map { |constraint| constraint_lines(constraint) }
          .join(" ; ")
      end

      def quote(text)
        JSON.generate(text.to_s)
      end

      # ---- JSON-LD rendering ----

      def jsonld_shape(shape)
        node = {
          "@id" => "ex:#{shape[:id]}",
          "@type" => "sh:NodeShape",
          "sh:targetClass" => { "@id" => "ex:#{shape[:entity]}" },
        }
        if shape[:abstract]
          node["rdfs:comment"] = "EXPRESS ABSTRACT SUPERTYPE"
        end
        unless shape[:supertypes].empty?
          node["sh:node"] = shape[:supertypes].map do |parent|
            { "@id" => "ex:#{parent}Shape" }
          end
        end
        unless shape[:properties].empty?
          node["sh:property"] = shape[:properties].map do |property|
            jsonld_property(property)
          end
        end
        node
      end

      def jsonld_property(property)
        node = { "sh:path" => jsonld_path(property[:path]) }
        property[:constraints].each { |constraint| jsonld_constraint(node, constraint) }
        node["sh:minCount"] = property[:min_count] if property[:min_count]
        node["sh:maxCount"] = property[:max_count] if property[:max_count]
        node["rdfs:comment"] = property[:comments].first unless property[:comments].empty?
        node
      end

      def jsonld_path(path)
        if path[:kind] == :inverse
          { "sh:inversePath" => { "@id" => "ex:#{path[:id]}" } }
        else
          { "@id" => "ex:#{path[:id]}" }
        end
      end

      def jsonld_constraint(node, constraint)
        case constraint[:kind]
        when :datatype
          node["sh:datatype"] = { "@id" => constraint[:value] }
        when :class
          node["sh:class"] = { "@id" => constraint[:value] }
        when :in
          node["sh:in"] = { "@list" => constraint[:values] }
        when :or
          node["sh:or"] = {
            "@list" => constraint[:branches].map { |branch| jsonld_branch(branch) },
          }
        end
      end

      def jsonld_branch(branch)
        branch.each_with_object({}) do |constraint, node|
          jsonld_constraint(node, constraint)
        end
      end
    end
  end
end
