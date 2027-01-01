# frozen_string_literal: true

require "thor"
require "fileutils"
require "json"
require "yaml"

module Expressir
  module Commands
    # `decompose` — the reverse of `flatten`: splits one long-form schema
    # into modular short-form schemas linked with USE FROM / REFERENCE
    # FROM interfaces (expressir#1087).
    class Decompose < Base
      def run(path)
        unless File.file?(path)
          raise Thor::Error, "file not found: #{path}"
        end

        repository = Expressir::Express::Parser.from_file(
          path, skip_references: true
        )
        schema = select_schema(repository)
        plan = load_plan(options[:plan])

        decomposer = Expressir::Express::Decomposer.new(
          schema,
          plan: plan,
          root_name: options[:root_name],
          unmunge: options[:unmunge],
        ).decompose

        if options[:output_dir]
          write_directory(decomposer, options[:output_dir])
          say "Decomposed into #{decomposer.schemas.size} schema(s) in " \
              "#{options[:output_dir]}"
        elsif options[:output]
          File.write(options[:output], decomposer.text)
          say "Decomposed schema written to #{options[:output]}"
        else
          $stdout.write(decomposer.text)
        end
      rescue Expressir::Express::Decomposer::Error => e
        raise Thor::Error, e.message
      end

      private

      def select_schema(repository)
        schemas = Array(repository.schemas).compact
        raise Thor::Error, "input contains no schema" if schemas.empty?

        requested = options[:schema]
        if requested
          selected = schemas.find do |schema|
            schema.id.safe_downcase == requested.to_s.safe_downcase
          end
          raise Thor::Error, "schema '#{requested}' not found in input" unless selected

          return selected
        end

        if schemas.size > 1
          raise Thor::Error, "input declares #{schemas.size} schemas; " \
                             "pass --schema NAME to select the longform schema"
        end
        schemas.first
      end

      def load_plan(plan_path)
        return nil if plan_path.nil?

        unless File.file?(plan_path)
          raise Thor::Error, "plan file not found: #{plan_path}"
        end

        text = File.read(plan_path)
        plan = parse_plan(text, plan_path)
        unless plan.is_a?(Hash)
          raise Thor::Error, "decomposition plan must be a mapping of schema ids " \
                             "to declaration name lists"
        end
        plan
      rescue Psych::SyntaxError, JSON::ParserError => e
        raise Thor::Error, "could not parse plan #{plan_path}: #{e.message}"
      end

      def parse_plan(text, path)
        if path.end_with?(".json")
          JSON.parse(text)
        else
          YAML.safe_load(text, permitted_classes: [], aliases: true)
        end
      end

      def write_directory(decomposer, directory)
        FileUtils.mkdir_p(directory)
        decomposer.schema_texts.each do |schema_id, text|
          filename = "#{schema_id.safe_downcase}.exp"
          File.write(File.join(directory, filename), text)
          say "wrote #{File.join(directory, filename)}"
        end
      end
    end
  end
end
