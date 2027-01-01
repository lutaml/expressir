# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `migrate`: ISO 10303-11 edition migration (1994 <-> 2004), via
      # Express::DialectMigration. Returns the migrated EXPRESS text plus
      # diagnostics (unsupported constructs cite their clause).
      class Migrate < Tool
        DIALECTS = %w[1994 2004 10303-11:1994 10303-11:2004].freeze

        define(
          name: "migrate",
          description: "Migrate an EXPRESS schema between ISO 10303-11 editions " \
                       "(from/to: 1994 or 2004). 1994 -> 2004 rewrites Annex K " \
                       "inline supertype constraints to SUBTYPE_CONSTRAINT " \
                       "declarations; 2004 -> 1994 folds EXTENSIBLE/BASED_ON " \
                       "enumerations and selects (Annex G G.2.3/G.2.4), moves " \
                       "SUBTYPE_CONSTRAINT bodies and TOTAL_OVER rules back " \
                       "(G.2.5), converts bare ABSTRACT and GENERIC_ENTITY " \
                       "parameters/locals (G.2.6). Unsupported constructs are " \
                       "left unchanged and reported in diagnostics with clause " \
                       "citations (complete=false).",
          schema: {
            "type" => "object",
            "properties" => {
              "source" => { "type" => "string",
                            "description" => "EXPRESS source text (alternative to path)" },
              "path" => { "type" => "string",
                          "description" => "Path to an EXPRESS file (alternative to source)" },
              "paths" => {
                "type" => "array",
                "items" => { "type" => "string" },
                "description" => "Paths to one or more EXPRESS files migrated as one repository",
              },
              "from" => {
                "type" => "string",
                "enum" => DIALECTS,
                "description" => "Source ISO 10303-11 edition",
              },
              "to" => {
                "type" => "string",
                "enum" => DIALECTS,
                "description" => "Target ISO 10303-11 edition",
              },
            },
            "required" => ["from", "to"],
            "anyOf" => [
              { "required" => ["source"] },
              { "required" => ["path"] },
              { "required" => ["paths"] },
            ],
          },
        )

        private

        def perform(args)
          from = dialect(args, "from")
          to = dialect(args, "to")
          model = Inputs.schema_model(args, skip_references: true)
          result = Expressir::Express::DialectMigration.migrate(
            model, from: from, to: to
          )
          result.to_h
        end

        def dialect(args, key)
          value = args[key]
          if value.nil? || value.to_s.empty?
            raise ToolError, "provide #{key} (1994 or 2004)"
          end

          Expressir::Express::Dialect.normalize(value)
        rescue Expressir::InvalidOptionError => e
          raise ToolError, e.message
        end
      end
    end
  end
end
