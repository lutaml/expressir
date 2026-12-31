# frozen_string_literal: true

module Expressir
  module Mcp
    # Compact schema inventory: per-schema ids, version, file, interface
    # clauses, declaration counts and declaration names, plus totals.
    # Shared by the parse_schema (inventory format) and schema_inventory
    # tools.
    module Inventory
      COLLECTIONS = {
        "constants" => :constants,
        "types" => :types,
        "entities" => :entities,
        "subtype_constraints" => :subtype_constraints,
        "functions" => :functions,
        "rules" => :rules,
        "procedures" => :procedures,
      }.freeze

      module_function

      def build(model)
        schemas = Inputs.model_schemas(model).map { |schema| schema_entry(schema) }
        totals = COLLECTIONS.keys.to_h do |name|
          [name, schemas.sum { |entry| entry["counts"][name] }]
        end
        { "schemas" => schemas, "totals" => totals }
      end

      def schema_entry(schema)
        declarations = COLLECTIONS.to_h do |name, collection|
          names = Array(schema.public_send(collection)).filter_map do |declaration|
            declaration.id if declaration.respond_to?(:id)
          end
          [name, names]
        end
        {
          "id" => schema.id,
          "version" => schema.version&.value,
          "file" => schema.file,
          "interfaces" => Array(schema.interfaces).map do |interface|
            interface_entry(interface)
          end,
          "counts" => declarations.transform_values(&:size),
          "declarations" => declarations,
        }
      end

      def interface_entry(interface)
        schema = interface.schema
        {
          "kind" => interface.kind.to_s,
          "schema" => schema.respond_to?(:id) ? schema.id : schema,
          "items" => Array(interface.items).map do |item|
            interface_item(item)
          end,
        }
      end

      def interface_item(item)
        ref = item.ref
        name = ref.respond_to?(:id) ? ref.id : ref
        name = item.id if name.nil?
        if item.id && name && name.to_s != item.id.to_s
          "#{name} AS #{item.id}"
        else
          name.to_s
        end
      end
    end
  end
end
