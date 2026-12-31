# frozen_string_literal: true

module Expressir
  module Mcp
    module Tools
      # `evaluate`: the EXPRESS evaluator — expressions, builtin calls,
      # schema function calls, WHERE-rule checks and population checks.
      class Evaluate < Tool
        KINDS = %w[expression builtin function rules population].freeze

        define(
          name: "evaluate",
          description: "Evaluate EXPRESS with the Expressir evaluator. kind selects " \
                       "the mode: expression (evaluate `expression` with optional " \
                       "schema and variables), builtin (call a clause 15 builtin " \
                       "by name with `arguments`), function (call a schema " \
                       "function with `arguments`), rules (run WHERE-rule checks " \
                       "over a population) or population (run entity WHERE, " \
                       "UNIQUE and global RULE checks over a population). " \
                       "Arguments are JSON values: arrays for lists, booleans " \
                       "for logicals, {\"kind\":\"set\",\"elements\":[...]} for " \
                       "typed aggregates, {\"binary\":\"16\"} for binaries and " \
                       "{\"enumeration\":{\"type\":...,\"item\":...}} for " \
                       "enumerations.",
          schema: {
            "type" => "object",
            "properties" => {
              "kind" => {
                "type" => "string",
                "enum" => KINDS,
                "default" => "expression",
                "description" => "Evaluation mode",
              },
              "expression" => { "type" => "string",
                                "description" => "EXPRESS expression text (expression mode)" },
              "builtin" => { "type" => "string",
                             "description" => "Builtin function name, e.g. SIZEOF (builtin mode)" },
              "function" => { "type" => "string",
                              "description" => "Declared schema function name (function mode)" },
              "arguments" => {
                "type" => "array",
                "items" => {},
                "description" => "Positional arguments (builtin and function modes)",
              },
              "variables" => {
                "type" => "object",
                "additionalProperties" => {},
                "description" => "Name-to-value bindings for expression mode",
              },
              "source" => { "type" => "string",
                            "description" => "EXPRESS schema source text (optional for expression/builtin)" },
              "path" => { "type" => "string",
                          "description" => "Path to an EXPRESS schema file" },
              "schema_source" => { "type" => "string",
                                   "description" => "EXPRESS schema source text (alias of source)" },
              "schema_path" => { "type" => "string",
                                 "description" => "Path to an EXPRESS schema file (alias of path)" },
              "population_source" => { "type" => "string",
                                       "description" => "Part 21 exchange-structure text (rules/population, optional elsewhere)" },
              "population_path" => { "type" => "string",
                                     "description" => "Path to a Part 21 file" },
              "population" => {
                "type" => %w[object string],
                "description" => "Part 21 JSON interchange value or its JSON string",
              },
              "short_names" => {
                "type" => "object",
                "additionalProperties" => { "type" => "string" },
                "description" => "Short-name map: exchange keyword => entity name",
              },
            },
            "required" => ["kind"],
          },
        )

        private

        def perform(args)
          kind = args["kind"] || "expression"
          unless KINDS.include?(kind)
            raise ToolError, "kind must be one of: #{KINDS.join(', ')}"
          end

          case kind
          when "expression" then evaluate_expression(args)
          when "builtin" then evaluate_builtin(args)
          when "function" then evaluate_function(args)
          when "rules" then evaluate_rules(args)
          when "population" then evaluate_population(args)
          end
        end

        def evaluate_expression(args)
          text = args["expression"]
          raise ToolError, "expression mode requires an expression string" unless text.is_a?(String)

          schema = optional_schema(args)
          population = optional_population(args)
          env = Expressir::Eval::Environment.new(
            schema: schema, population: population,
          )
          env = bind_variables(env, args["variables"])
          node = parse_expression(text)
          value = Expressir::Eval::Expression.evaluate(node, env)
          { "kind" => "expression", "value" => Values.encode(value) }
        end

        def evaluate_builtin(args)
          name = args["builtin"]
          raise ToolError, "builtin mode requires a builtin name" unless name.is_a?(String)

          schema = optional_schema(args)
          population = optional_population(args)
          arguments = decode_arguments(args["arguments"])
          value = Expressir::Eval::Builtins.new(
            schema: schema, population: population,
          ).call(name, arguments)
          { "kind" => "builtin", "builtin" => name, "value" => Values.encode(value) }
        end

        def evaluate_function(args)
          name = args["function"]
          raise ToolError, "function mode requires a function name" unless name.is_a?(String)

          schema = required_schema(args, "function")
          population = optional_population(args)
          interpreter = Expressir::Eval::Interpreter.new(
            schema: schema, population: population,
          )
          unless interpreter.function(name)
            raise ToolError, "no function '#{name}' declared in schema '#{schema.id}'"
          end

          arguments = decode_arguments(args["arguments"])
          value = interpreter.call(name, arguments)
          { "kind" => "function", "function" => name, "value" => Values.encode(value) }
        end

        def evaluate_rules(args)
          schema = required_schema(args, "rules")
          population = required_population(args, "rules")
          results = Expressir::Eval::Rules.check(population, schema)
          {
            "kind" => "rules",
            "valid" => !Expressir::Eval::Rules.violated?(results),
            "results" => results.map do |result|
              {
                "instance" => result.instance,
                "rule_id" => result.rule_id.to_s,
                "status" => result.status.to_s,
                "message" => result.message,
              }
            end,
          }
        end

        def evaluate_population(args)
          schema = required_schema(args, "population")
          population = required_population(args, "population")
          findings = Expressir::Eval::Population.check(
            schema, population, short_names: Inputs.short_names(args)
          )
          {
            "kind" => "population",
            "valid" => findings.empty?,
            "findings" => findings.map do |finding|
              {
                "kind" => finding.kind.to_s,
                "instance" => finding.instance,
                "rule_id" => finding.rule_id.to_s,
                "message" => finding.message,
              }
            end,
          }
        end

        def parse_expression(text)
          source = "SCHEMA __mcp_eval__;\n" \
                   "CONSTANT\n  __probe__ : INTEGER := " \
                   "#{text.to_s.strip.sub(/;\s*\z/, '')};\n" \
                   "END_CONSTANT;\nEND_SCHEMA;\n"
          model = Expressir::Express::Parser.from_exp(source)
          node = Array(model.schemas.first&.constants).first&.expression
          raise ToolError, "expression could not be parsed: #{text}" unless node

          node
        rescue Expressir::Express::Error::ExpressError, Expressir::Error => e
          raise ToolError, "expression parse failed: #{e.message}"
        end

        def bind_variables(env, variables)
          return env if variables.nil?
          raise ToolError, "variables must be an object" unless variables.is_a?(Hash)

          variables.reduce(env) do |current, (name, value)|
            current.define(name.to_s, Values.decode(value))
          end
        end

        def decode_arguments(value)
          return [] if value.nil?
          raise ToolError, "arguments must be an array" unless value.is_a?(Array)

          value.map { |argument| Values.decode(argument) }
        end

        def optional_schema(args)
          return nil unless %w[source path schema_source schema_path].any? do |key|
            args.key?(key)
          end

          Inputs.first_schema(Inputs.schema_model(args, prefix: "schema"))
        end

        def required_schema(args, kind)
          schema = optional_schema(args)
          raise ToolError, "#{kind} mode requires a schema (source or path)" unless schema

          schema
        end

        def optional_population(args)
          Inputs.population_model(args, required: false)
        end

        def required_population(args, kind)
          population = optional_population(args)
          raise ToolError, "#{kind} mode requires a population" unless population

          population
        end
      end
    end
  end
end
