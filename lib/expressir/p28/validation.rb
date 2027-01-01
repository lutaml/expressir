# frozen_string_literal: true

require "tmpdir"

module Expressir
  module P28
    # Validation hooks for the configured binding (D-04).
    #
    # Three clause 8/10 directives place XML Schema content outside the
    # derived schema:
    #
    # - implementation (10.2.21): a user-supplied xs:simpleType or
    #   xs:complexType definition replaces the nominal entity complexType
    #   or accessor data type;
    # - ref (10.2.19): the accessor references an element or attribute
    #   declaration in an associated namespace;
    # - containerObject implementation (10.3.7.3): the replacement
    #   complexType is user-supplied (with the root-element enumeration
    #   supplied separately by the derived context uos complexType).
    #
    # The clause 9 value encoding stays nominal in every case (clause 9
    # encodes values by their nominal EXPRESS data type; 10.2.21 leaves
    # validity against the user type to the user). This module closes the
    # residual by compiling the derived schema together with the
    # user-supplied XML Schema documents and reporting deterministic
    # validation results, and by resolving external declarations so
    # callers (and the specs) can inspect the external content model.
    module Validation
      BASE_SCHEMA_FILE = "iso-10303-28-base.xsd"
      DERIVED_SCHEMA_FILE = "derived.xsd"
      DECLARATION_KINDS = %w[element attribute simpleType complexType].freeze

      module_function

      # Compiles the derived configured XML Schema together with the
      # Base XML Schema and the user-supplied external XML Schema
      # documents.
      #
      # The derived schema is compiled in its standard import form (the
      # Base XML Schema is a sibling document, so implementation
      # fragments referring to exp: components resolve). Each external
      # schema is written to a deterministic location and imported by
      # the derived schema.
      #
      # @param schema [Model::Declarations::Schema]
      # @param configuration [Configuration]
      # @param external_schemas [Hash] namespace URI => XML Schema
      #   document source (String), or a Hash value with :source/:location
      #   keys, or an Array of { namespace:, source:, location: } hashes.
      # @param format_options [Hash] forwarded to Xsd.format (prefix,
      #   target_namespace, ...)
      # @return [Moxml::XSD::Schema] a compiled schema handle:
      #   #valid?(xml), #validate(xml), #compile_error
      def compile(schema, configuration: Configuration.empty,
                  external_schemas: {}, **format_options)
        entries = normalize_external_schemas(external_schemas)
        Dir.mktmpdir("expressir-p28-validation-") do |dir|
          base_path = File.join(dir, BASE_SCHEMA_FILE)
          File.write(base_path, Xsd.base_schema)
          locations = entries.to_h do |entry|
            [entry[:namespace], entry[:location]]
          end
          derived = Xsd.format(
            schema,
            configuration: configuration,
            base_schema_location: BASE_SCHEMA_FILE,
            external_schema_locations: locations,
            **format_options,
          )
          derived_path = File.join(dir, DERIVED_SCHEMA_FILE)
          File.write(derived_path, derived)
          paths = [derived_path, base_path]
          entries.each do |entry|
            path = File.join(dir, entry[:location])
            File.write(path, entry[:source])
            paths << path
          end
          return Moxml::Context.new.xsd_set(*paths)
        end
      end

      # Validates a clause 9 uos XML document against the derived schema
      # plus the user-supplied external schemas.
      #
      # @return [Array<Moxml::XSD::ValidationError>] empty when valid
      def validate(xml, schema, configuration: Configuration.empty,
                   external_schemas: {}, **format_options)
        compile(
          schema, configuration: configuration,
                  external_schemas: external_schemas, **format_options
        ).validate(xml)
      end

      def valid?(xml, schema, configuration: Configuration.empty,
                  external_schemas: {}, **format_options)
        compile(
          schema, configuration: configuration,
                  external_schemas: external_schemas, **format_options
        ).valid?(xml)
      end

      # Resolves an external declaration (10.2.19 ref target, or a
      # 10.2.21 implementation type) in the user-supplied XML Schema
      # documents.
      #
      # @param qname [String] prefixed QName (e.g. "ext:foo") or local
      #   name; a prefix resolves through the configuration's
      #   namespace alias directives (10.2.18/8.7)
      # @param external_schemas [Hash] as for compile
      # @param configuration [Configuration, nil] namespace alias source
      # @return [Hash, nil] { namespace:, name:, kind:, type:,
      #   target_namespace:, source: } with kind one of :element,
      #   :attribute, :simple_type, :complex_type
      def external_declaration(qname, external_schemas:, configuration: nil)
        text = qname.to_s
        prefix, local = text.include?(":") ? text.split(":", 2) : [nil, text]
        namespace = prefix && namespace_for_prefix(configuration, prefix)
        normalize_external_schemas(external_schemas).each do |entry|
          next if namespace && entry[:namespace] != namespace

          declaration = declaration_in(entry[:source], local)
          next unless declaration

          return declaration.merge(
            namespace: entry[:namespace],
            source: entry[:source],
          )
        end
        nil
      end

      def namespace_for_prefix(configuration, prefix)
        return nil unless configuration

        directive = configuration.schema_namespaces.find do |namespace|
          namespace.prefix == prefix
        end
        directive&.uri
      end

      def declaration_in(source, local)
        root = Moxml::Context.new.parse(source).root
        child = root.children.grep(Moxml::Element).find do |node|
          DECLARATION_KINDS.include?(node.name) &&
            node.attribute("name")&.value == local
        end
        return nil unless child

        kind = {
          "element" => :element,
          "attribute" => :attribute,
          "simpleType" => :simple_type,
          "complexType" => :complex_type,
        }.fetch(child.name)
        {
          name: local,
          kind: kind,
          type: child.attribute("type")&.value,
          target_namespace: root.attribute("targetNamespace")&.value,
        }
      end

      # Normalizes the external schema argument into ordered entries
      # with a deterministic file location per namespace.
      def normalize_external_schemas(external_schemas)
        return [] if external_schemas.nil?

        pairs = if external_schemas.respond_to?(:each_pair)
                  external_schemas.each_pair.to_a
                else
                  Array(external_schemas).map do |entry|
                    [entry[:namespace] || entry["namespace"], entry]
                  end
                end
        pairs.each_with_index.map do |(namespace, value), index|
          if value.respond_to?(:key?)
            source = value[:source] || value["source"]
            location = value[:location] || value["location"]
          else
            source = value
            location = nil
          end
          {
            namespace: namespace.to_s,
            source: source.to_s,
            location: (location || "external-#{index}.xsd").to_s,
          }
        end
      end
    end
  end
end
