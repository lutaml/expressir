# frozen_string_literal: true

module Expressir
  module Lsp
    # Shared callable vocabulary for signature help and inlay hints:
    # Annex B builtin parameter names and the EXPRESS attribute order of
    # entity constructors (supertype attributes first, then own).
    module Callables
      # Annex B builtin functions with their parameter names: builtins
      # have no declaration in the model.
      BUILTIN_PARAMETERS = {
        "ABS" => ["value"],
        "ACOS" => ["value"],
        "ASIN" => ["value"],
        "ATAN" => ["value"],
        "BLENGTH" => ["value"],
        "COS" => ["value"],
        "EXISTS" => ["value"],
        "EXP" => ["value"],
        "FORMAT" => %w[value format],
        "HIBOUND" => ["aggregate"],
        "HIINDEX" => ["aggregate"],
        "INSERT" => %w[aggregate position value],
        "LENGTH" => ["value"],
        "LN" => ["value"],
        "LOBOUND" => ["aggregate"],
        "LOINDEX" => ["aggregate"],
        "LOG" => ["value"],
        "LOG2" => ["value"],
        "LOG10" => ["value"],
        "NVL" => %w[value fallback],
        "ODD" => ["value"],
        "REMOVE" => %w[aggregate position],
        "ROLESOF" => ["value"],
        "SIN" => ["value"],
        "SIZEOF" => ["aggregate"],
        "SQRT" => ["value"],
        "TAN" => ["value"],
        "TYPEOF" => ["value"],
        "USEDIN" => %w[value role],
        "VALUE" => ["value"],
        "VALUE_IN" => %w[value aggregate],
        "VALUE_UNIQUE" => ["aggregate"],
      }.freeze

      module_function

      def builtin_parameters(name)
        BUILTIN_PARAMETERS[name.to_s.upcase]
      end

      # Resolves the identifier at `byte` through the enclosing scopes
      # and the schema's USE/REFERENCE interfaces.
      def resolve(workspace, document, name, byte)
        scopes = document.enclosing_scopes(byte)
        scopes.each do |scope|
          found = begin
            scope.find(name)
          rescue StandardError
            nil
          end
          return { node: found, doc: document } if found
        end
        schema = scopes.find { |scope| scope.is_a?(Model::Declarations::Schema) }
        schema && workspace.resolve_interface(schema, name)
      end

      def parameter_names(declaration)
        Array(declaration.parameters).filter_map do |parameter|
          parameter.respond_to?(:id) ? parameter.id : nil
        end
      end

      # Explicit attributes of an entity in constructor-argument order:
      # inherited supertype attributes first, then the entity's own.
      def attributes_in_order(workspace, entity, document, seen = {})
        key = entity.path.to_s.downcase
        return [] if seen[key]

        seen[key] = true
        inherited = Array(entity.subtype_of).flat_map do |reference|
          resolved = workspace.resolve_reference(document, reference)
          next [] unless resolved &&
            resolved[:node].is_a?(Model::Declarations::Entity)

          attributes_in_order(workspace, resolved[:node],
                              resolved[:doc] || document, seen)
        end
        inherited + explicit_attributes(entity)
      end

      def explicit_attributes(entity)
        Array(entity.attributes).select do |attribute|
          !attribute.respond_to?(:kind) ||
            [nil, Model::Declarations::Attribute::EXPLICIT].include?(attribute.kind)
        end
      end
    end
  end
end
