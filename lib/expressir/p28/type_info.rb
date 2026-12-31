# frozen_string_literal: true

module Expressir
  module P28
    # Resolves an attribute's EXPRESS data type to its fundamental face
    # for the configured binding (clause 8.2/8.3/8.4 and clause 9.8/9.10):
    # defined-type chains, aggregate base types, enumerations, entities
    # and the builtin simple types.
    module TypeInfo
      Info = Struct.new(
        :kind, :entity, :defined_type, :defined_type_ids, :aggregate,
        :base, :enumeration, :raw, keyword_init: true
      ) do
        def entity?
          kind == :entity
        end

        def aggregate?
          kind == :aggregate
        end

        def enumeration?
          kind == :enumeration
        end

        def select?
          kind == :select
        end

        def simple?
          %i[boolean logical integer real number string binary].include?(kind)
        end

        def primitive_keyword
          {
            boolean: "BOOLEAN", logical: "LOGICAL", integer: "INTEGER",
            real: "REAL", number: "NUMBER", string: "STRING",
            binary: "BINARY"
          }[kind]
        end

        def fundamental_keyword
          return primitive_keyword if primitive_keyword
          return "ENUMERATION" if enumeration?
          return "ENTITY" if entity?
          return "SELECT" if select?

          base&.fundamental_keyword if aggregate?
        end

        # The type directive select candidates, most specific first
        # (clause 10.5.5: a directive on a data type applies to its
        # specializations).
        def type_ids
          ids = Array(defined_type_ids).dup
          ids << primitive_keyword if primitive_keyword
          ids << fundamental_keyword if aggregate? && fundamental_keyword &&
            !ids.include?(fundamental_keyword)
          ids
        end

        def map_fundamental
          case kind
          when :binary then :binary
          when :integer then :integer
          when :real then :real
          when :number then :number
          when :string then :string
          when :aggregate then base&.map_fundamental
          end
        end
      end

      BASE_WRAPPERS = {
        boolean: "boolean-wrapper",
        logical: "logical-wrapper",
        integer: "long-wrapper",
        real: "double-wrapper",
        number: "decimal-wrapper",
        string: "string-wrapper",
        binary: "hexBinary-wrapper",
      }.freeze

      STRING_MAP_WRAPPERS = {
        "xs:string" => "generalString-wrapper",
        "xs:language" => "language-wrapper",
        "xs:Name" => "Name-wrapper",
        "xs:QName" => "QName-wrapper",
        "xs:NMTOKEN" => "NMTOKEN-wrapper",
        "xs:anyURI" => "anyURI-wrapper",
      }.freeze

      module_function

      def resolve(schema, type, type_ids: [])
        case type
        when Model::DataTypes::Enumeration
          info(:enumeration, type: type, enumeration: type,
                             type_ids: type_ids)
        when Model::DataTypes::Boolean
          info(:boolean, type: type, type_ids: type_ids)
        when Model::DataTypes::Logical
          info(:logical, type: type, type_ids: type_ids)
        when Model::DataTypes::Integer
          info(:integer, type: type, type_ids: type_ids)
        when Model::DataTypes::Real
          info(:real, type: type, type_ids: type_ids)
        when Model::DataTypes::Number
          info(:number, type: type, type_ids: type_ids)
        when Model::DataTypes::String
          info(:string, type: type, type_ids: type_ids)
        when Model::DataTypes::Binary
          info(:binary, type: type, type_ids: type_ids)
        when Model::DataTypes::Select
          info(:select, type: type, type_ids: type_ids)
        when Model::DataTypes::Array, Model::DataTypes::List,
             Model::DataTypes::Set, Model::DataTypes::Bag,
             Model::DataTypes::Aggregate
          resolve_aggregate(schema, type, type_ids)
        else
          resolve_reference(schema, type, type_ids)
        end
      end

      def info(kind, type:, type_ids:, entity: nil, defined_type: nil,
               aggregate: nil, base: nil, enumeration: nil)
        Info.new(
          kind: kind, raw: type, entity: entity,
          defined_type: defined_type, defined_type_ids: type_ids,
          aggregate: aggregate, base: base, enumeration: enumeration
        )
      end

      def resolve_aggregate(schema, type, type_ids)
        if type.respond_to?(:base_type) && type.base_type
          base = resolve(schema, type.base_type, type_ids: type_ids)
          return info(:aggregate, type: type, type_ids: type_ids,
                                  aggregate: type, base: base)
        end

        resolve_reference(schema, type, type_ids)
      end

      def resolve_reference(schema, type, type_ids)
        name = reference_name(type)
        return info(:unknown, type: type, type_ids: type_ids) unless name

        entity = find_entity(schema, name)
        if entity
          return info(:entity, type: type, type_ids: type_ids, entity: entity)
        end

        defined = find_type(schema, name)
        if defined
          underlying = resolve(schema, defined.underlying_type,
                               type_ids: type_ids + [defined.id])
          underlying.defined_type = defined
          return underlying
        end

        kind = builtin_kind(name)
        return info(:unknown, type: type, type_ids: type_ids) unless kind

        info(kind, type: type, type_ids: type_ids)
      end

      def reference_name(type)
        return nil unless type.is_a?(Model::References::SimpleReference)

        if type.respond_to?(:base_path) && type.base_path
          type.base_path.to_s.split(".").last
        else
          type.id
        end
      end

      def find_entity(schema, name)
        Array(schema.entities).find do |entity|
          entity.id&.safe_downcase == name&.safe_downcase
        end
      end

      def find_type(schema, name)
        Array(schema.types).find do |type|
          type.id&.safe_downcase == name&.safe_downcase
        end
      end

      def builtin_kind(name)
        {
          "boolean" => :boolean, "logical" => :logical,
          "integer" => :integer, "real" => :real, "number" => :number,
          "string" => :string, "binary" => :binary
        }[name.to_s.downcase]
      end

      # 7.4.1/7.4.3/8.4.1-8.4.3: the local XML name of the instance
      # element corresponding to a value of +info+, before namespace
      # qualification. Defined types live in the target namespace;
      # builtin wrappers live in the Base XML Schema (exp:).
      def instance_element_name(info, config, map: nil)
        if info.defined_type
          mapped = config.name_for(info.defined_type.id, kind: :type)
          return "#{mapped}-wrapper" if info.simple? || info.enumeration?

          return mapped
        end

        return base_wrapper_name(info, map) if info.simple?

        # Anonymous aggregate instance elements use Seq-<base>
        # (7.2.2.3.1/7.4.2.1/7.4.2.2/8.4.2); the base name is the
        # element name of the base instance element.
        if info.aggregate?
          return aggregate_instance_element_name(info, config, map: map)
        end

        nil
      end

      # 8.4.2: anonymous aggregate instance element name. Sequence-of-rows
      # nests the inner row name with a lowercase "seq-": Seq-seq-<base>.
      def aggregate_instance_element_name(info, config, map: nil)
        return config.name_for(info.defined_type.id, kind: :type) if
          info.defined_type

        base = info.base
        return "Seq-#{config.name_for(base.entity.id, kind: :entity)}" if
          base&.entity?

        if base&.aggregate?
          inner = aggregate_instance_element_name(base, config, map: map)
          return "Seq-#{inner.sub(/\ASeq-/, 'seq-')}"
        end
        if base&.defined_type
          name = config.name_for(base.defined_type.id, kind: :type)
          return "Seq-#{name}-wrapper" if base.simple? || base.enumeration?

          return "Seq-#{name}"
        end

        base_map = map ||
          (base&.simple? ? config.map_for(type_ids: base.type_ids) : nil)
        "Seq-#{base_wrapper_name(base, base_map)}"
      end

      # 8.2.2.4: nested aggregate structure helpers.
      def array_of_array?(info)
        return false unless info.aggregate? && info.base&.aggregate?

        info.aggregate.is_a?(Model::DataTypes::Array) &&
          info.base.aggregate.is_a?(Model::DataTypes::Array)
      end

      def deepest_base_info(info)
        return info unless info.aggregate?

        deepest_base_info(info.base)
      end

      def base_wrapper_name(info, map)
        case info.kind
        when :binary
          map == "xs:base64Binary" ? "base64Binary-wrapper" : "hexBinary-wrapper"
        when :integer
          map == "xs:decimal" ? "integer-wrapper" : "long-wrapper"
        when :real
          map == "xs:decimal" ? "decimal-wrapper" : "double-wrapper"
        when :number
          map == "xs:double" ? "double-wrapper" : "decimal-wrapper"
        when :string
          STRING_MAP_WRAPPERS.fetch(map) do
            BASE_WRAPPERS.fetch(:string)
          end
        else
          BASE_WRAPPERS.fetch(info.kind)
        end
      end
    end
  end
end
