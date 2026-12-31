# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `flatten_schema`: the SHTOLO Annex G longform of a root schema.
      class FlattenSchema < Tool
        EXTENDERS = %w[all none].freeze

        define(
          name: "flatten_schema",
          description: "Flatten a multi-schema EXPRESS input (source or path " \
                       "with its interface closure) into a single ISO " \
                       "10303-11:1994 longform schema (SHTOLO, Annex G) and " \
                       "return the formatted EXPRESS text. extenders selects " \
                       "'all' (fold extensible types, default) or 'none'; " \
                       "typeof=true prepends the TYPEOF supertype-chain " \
                       "comments.",
          schema: {
            "type" => "object",
            "properties" => {
              "source" => { "type" => "string",
                            "description" => "EXPRESS source text (alternative to path)" },
              "path" => { "type" => "string",
                          "description" => "Path to the root EXPRESS file" },
              "manifest" => { "type" => "string",
                              "description" => "ELF schema manifest YAML defining where schemas live" },
              "stepmod" => { "type" => "string",
                             "description" => "STEPmod checkout root (directory-convention fallback)" },
              "schema" => { "type" => "string",
                            "description" => "Root schema id to flatten (default: the schema declared in path)" },
              "longform_name" => { "type" => "string",
                                   "description" => "Longform SCHEMA id (default: <root>_lf)" },
              "extenders" => { "type" => "string", "enum" => EXTENDERS,
                               "default" => "all",
                               "description" => "Extensible type handling" },
              "typeof" => { "type" => "boolean", "default" => false,
                            "description" => "Prepend TYPEOF comments to every entity" },
            },
            "anyOf" => [
              { "required" => ["source"] },
              { "required" => ["path"] },
            ],
          },
        )

        private

        def perform(args)
          extenders = args["extenders"] || "all"
          unless EXTENDERS.include?(extenders)
            raise ToolError, "extenders must be one of: #{EXTENDERS.join(', ')}"
          end

          typeof_flag = Inputs.bool(args, "typeof", false)
          root, repository = root_for(args)
          name = args["longform_name"].is_a?(String) ? args["longform_name"] : "#{root.id}_lf"
          shtolo = Expressir::Express::Shtolo.new(
            root, repository,
            longform_name: name,
            extenders: extenders.to_sym,
            typeof: typeof_flag
          ).flatten
          {
            "root" => root.id,
            "longform_name" => shtolo.schema.id,
            "text" => Expressir::Express::Formatter.format(shtolo.schema),
          }
        end

        def root_for(args)
          if args["path"].is_a?(String)
            path = Inputs.existing_path(args["path"], "path")
            root, repository = Expressir::Commands::ParityInputs.root_schema(
              path,
              manifest: string_option(args, "manifest"),
              stepmod: string_option(args, "stepmod"),
            )
          elsif args["source"].is_a?(String)
            repository = Expressir::Express::Parser.from_exp(
              args["source"], skip_references: true
            )
            root = Inputs.first_schema(repository)
          else
            raise ToolError, "provide source or path"
          end
          if args["schema"].is_a?(String)
            root = Inputs.select_schema(repository, args["schema"])
          end
          raise ToolError, "root schema not found in input" unless root

          [root, repository]
        rescue Thor::Error => e
          raise ToolError, e.message
        end

        def string_option(args, key)
          value = args[key]
          return nil if value.nil?
          raise ToolError, "#{key} must be a string" unless value.is_a?(String)

          value
        end
      end
    end
  end
end
