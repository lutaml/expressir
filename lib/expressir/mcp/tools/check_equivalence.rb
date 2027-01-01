# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `check_equivalence`: semantic equivalence between a short-form
      # repository and its flattened longform.
      class CheckEquivalence < Tool
        EXTENDERS = %w[all none].freeze
        ENGINES = %w[auto ruby native].freeze

        define(
          name: "check_equivalence",
          description: "Check semantic equivalence between a short-form " \
                       "EXPRESS closure (source or path) and its flattened " \
                       "ISO 10303-11:1994 longform (longform/longform_path, " \
                       "or generated with flatten_schema semantics when " \
                       "omitted). Compares declaration sets, inheritance, " \
                       "subtype constraints, interface resolution, attribute " \
                       "types, rules and remarks independent of declaration " \
                       "ordering and formatting, returning each structural " \
                       "difference with its ISO clause context.",
          schema: {
            "type" => "object",
            "properties" => {
              "source" => { "type" => "string",
                            "description" => "Short-form EXPRESS source text (alternative to path)" },
              "path" => { "type" => "string",
                          "description" => "Path to the short-form root EXPRESS file" },
              "manifest" => { "type" => "string",
                              "description" => "ELF schema manifest YAML defining where schemas live" },
              "stepmod" => { "type" => "string",
                             "description" => "STEPmod checkout root (directory-convention fallback)" },
              "schema" => { "type" => "string",
                            "description" => "Short-form root schema id (default: the schema declared in path or first schema)" },
              "longform" => { "type" => "string",
                              "description" => "Longform EXPRESS text (alternative to longform_path or generation)" },
              "longform_path" => { "type" => "string",
                                   "description" => "Path to the longform EXPRESS file" },
              "longform_name" => { "type" => "string",
                                   "description" => "Generated longform SCHEMA id (default: <root>_lf)" },
              "extenders" => { "type" => "string", "enum" => EXTENDERS,
                               "default" => "all",
                               "description" => "Extensible type handling the longform was flattened with" },
              "prune" => { "type" => "boolean", "default" => true,
                           "description" => "Whether the G.1.9 prune pass was applied" },
              "typeof" => { "type" => "boolean", "default" => false,
                            "description" => "Validate TYPEOF remarks on the longform entities" },
              "ignore_remarks" => { "type" => "boolean", "default" => false,
                                    "description" => "Skip declaration remark comparison" },
              "engine" => { "type" => "string", "enum" => ENGINES,
                            "default" => "auto",
                            "description" => "Flatten engine when the longform is generated" },
            },
            "anyOf" => [
              { "required" => ["source"] },
              { "required" => ["path"] },
            ],
          },
        )

        private

        def perform(args)
          extenders = (args["extenders"] || "all").to_s
          unless EXTENDERS.include?(extenders)
            raise ToolError, "extenders must be one of: #{EXTENDERS.join(', ')}"
          end

          engine = (args["engine"] || "auto").to_s
          unless ENGINES.include?(engine)
            raise ToolError, "engine must be one of: #{ENGINES.join(', ')}"
          end

          root, repository = short_form(args)
          longform = longform_for(args, root, repository, extenders, engine)

          result = Expressir::Express::Equivalence.new(
            repository,
            longform,
            root: root,
            extenders: extenders.to_sym,
            prune: Inputs.bool(args, "prune", true),
            typeof: Inputs.bool(args, "typeof", false),
            ignore_remarks: Inputs.bool(args, "ignore_remarks", false),
          ).check
          result.to_h.merge("report" => result.report)
        rescue Expressir::Express::Equivalence::InputError => e
          raise ToolError, e.message
        end

        def short_form(args)
          if args["path"].is_a?(String)
            path = Inputs.existing_path(args["path"], "path")
            files = Expressir::Commands::ParityInputs.closure_paths(
              path,
              manifest: string_option(args, "manifest"),
              stepmod: string_option(args, "stepmod"),
            ).select { |file| File.exist?(file) }
            repository = Expressir::Express::Parser.from_files(
              files, skip_references: true, max_processes: 1
            )
            root = if args["schema"].is_a?(String)
                     Inputs.select_schema(repository, args["schema"])
                   else
                     declared = File.read(path)[/^SCHEMA\s+(\w+)/i, 1]
                     repository.schemas.find do |schema|
                       schema.id.safe_downcase == declared.to_s.safe_downcase
                     end || repository.schemas.first
                   end
            raise ToolError, "schema for #{path} not found in closure" unless root

            return [root, repository]
          end

          if args["source"].is_a?(String)
            repository = Expressir::Express::Parser.from_exp(
              args["source"], skip_references: true
            )
            root = Inputs.select_schema(repository, args["schema"])
            return [root, repository]
          end

          raise ToolError, "provide source or path"
        rescue Thor::Error => e
          raise ToolError, e.message
        end

        def longform_for(args, root, repository, extenders, engine)
          if args["longform_path"].is_a?(String)
            path = Inputs.existing_path(args["longform_path"], "longform_path")
            return Expressir::Express::Parser.from_file(path,
                                                        skip_references: true)
          end
          if args["longform"].is_a?(String)
            return Expressir::Express::Parser.from_exp(args["longform"],
                                                       skip_references: true)
          end

          name = args["longform_name"].is_a?(String) ? args["longform_name"] : "#{root.id}_lf"
          native = case engine
                   when "ruby" then false
                   when "native" then true
                   end
          Expressir::Express::Shtolo.new(
            root, repository,
            longform_name: name,
            extenders: extenders.to_sym,
            prune: Inputs.bool(args, "prune", true),
            typeof: Inputs.bool(args, "typeof", false),
            native: native
          ).flatten.schema
        rescue NotImplementedError => e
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
