# frozen_string_literal: true

module Expressir
  module Interop
    # EXPRESS-G (ISO 10303-11:2004 Annex D) emission in DIM 0.2
    # (expressir#1055, #1056).
    #
    # The entity-level emitter walks a schema and emits the Annex D
    # symbols and relationship lines; the schema-level emitter draws
    # schemas and their USE/REFERENCE interfaces; PagePlan reads the
    # `__expressg` remark blocks (and their `[.svgmap]` hotspot lists)
    # of a schema; Pages composes one DIM document per page, with
    # cross-page connectors and hotspot links.
    module Expressg
      DIM_VERSION = "0.2"
      NOTATION = "express-g"

      autoload :Dim, "#{__dir__}/expressg/dim"
      autoload :EntityPageBuilder, "#{__dir__}/expressg/entity_page_builder"
      autoload :EntityGraph, "#{__dir__}/expressg/entity_graph"
      autoload :EntityLevel, "#{__dir__}/expressg/entity_level"
      autoload :ModelSupport, "#{__dir__}/expressg/model_support"
      autoload :PagePlan, "#{__dir__}/expressg/page_plan"
      autoload :Pages, "#{__dir__}/expressg/pages"
      autoload :SchemaLevel, "#{__dir__}/expressg/schema_level"

      module_function

      # DIM 0.2 entity-level document (Hash) for one schema.
      def entity_level(schema, **)
        EntityLevel.new(schema, **).export
      end

      # Serialized entity-level DIM 0.2 document.
      def entity_json(schema, **)
        EntityLevel.new(schema, **).export_json
      end

      # DIM 0.2 schema-level document (Hash) for the given schemas.
      def schema_level(schemas, **)
        SchemaLevel.new(schemas, **).export
      end

      # Serialized schema-level DIM 0.2 document.
      def schema_json(schemas, **)
        SchemaLevel.new(schemas, **).export_json
      end

      # Page plan from the schema's `__expressg` remark items.
      def page_plan(schema, **)
        PagePlan.from_schema(schema, **)
      end

      # Page-level DIM 0.2 documents (Array<Hash>) for a schema.
      def pages(schema, **)
        Pages.new(schema, **).export
      end
    end
  end
end
