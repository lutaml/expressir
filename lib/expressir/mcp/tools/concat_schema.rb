# frozen_string_literal: true

require "stringio"

module Expressir
  module Mcp
    module Tools
      # `concat_schema`: the interface closure of a root schema rendered as
      # the eengine-style concatenated EXPRESS artifact.
      class ConcatSchema < Tool
        define(
          name: "concat_schema",
          description: "Concatenate the interface closure of a root EXPRESS " \
                       "file into one artifact: the root schema plus every " \
                       "schema reachable through USE FROM / REFERENCE FROM, " \
                       "ordered by schema name. manifest/stepmod resolve schema " \
                       "locations; schema selects a different root schema id.",
          schema: {
            "type" => "object",
            "properties" => {
              "path" => { "type" => "string",
                          "description" => "Path to the root EXPRESS file" },
              "manifest" => { "type" => "string",
                              "description" => "ELF schema manifest YAML defining where schemas live" },
              "stepmod" => { "type" => "string",
                             "description" => "STEPmod checkout root (directory-convention fallback)" },
              "schema" => { "type" => "string",
                            "description" => "Root schema id to expand (default: the schema declared in path)" },
            },
            "required" => ["path"],
          },
        )

        private

        def perform(args)
          root, repository = root_for(args)
          concat(root, repository)
        end

        def root_for(args)
          path = args["path"]
          raise ToolError, "concat_schema requires path to the root EXPRESS file" unless path.is_a?(String)

          path = Inputs.existing_path(path, "path")
          root, repository = Expressir::Commands::ParityInputs.root_schema(
            path,
            manifest: string_option(args, "manifest"),
            stepmod: string_option(args, "stepmod"),
          )
          if args["schema"].is_a?(String)
            root = Inputs.select_schema(repository, args["schema"])
          end
          raise ToolError, "schema for #{path} not found in closure" unless root

          [root, repository]
        rescue Thor::Error => e
          raise ToolError, e.message
        end

        def concat(root, repository)
          core = Expressir::Express::Core
          if core.bind?(:concat_schema)
            begin
              ids, artifact = core.concat_schema(repository, root)
              return {
                "root" => root.id,
                "schemas" => ids,
                "artifact" => artifact,
                "engine" => "native",
              }
            rescue NotImplementedError, RuntimeError
              # fall through to the Ruby closure walk
            end
          end
          schemas = Expressir::Express::Concatenator.closure(root, repository)
          io = StringIO.new
          Expressir::Express::Concatenator.write(io, schemas)
          {
            "root" => root.id,
            "schemas" => schemas.map(&:id),
            "artifact" => io.string,
            "engine" => "ruby",
          }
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
