# frozen_string_literal: true

require "thor"
require "json"

module Expressir
  module Commands
    # `equivalent` — semantic equivalence between a short-form schema
    # closure and its flattened longform (expressir#1087). Exits 1 when
    # structural differences are reported.
    class Equivalent < Base
      FORMATS = %w[text json].freeze
      ENGINES = %w[auto ruby native].freeze

      def run(short_path, longform_path = nil)
        engine_option
        root, repository = short_form(short_path)
        longform = longform_for(root, repository, longform_path)

        result = Expressir::Express::Equivalence.new(
          repository,
          longform,
          root: root,
          extenders: extract_extenders,
          prune: prune?,
          typeof: options[:typeof] ? true : false,
          ignore_remarks: options[:ignore_remarks] ? true : false,
        ).check

        emit(result)
        return if result.equivalent?

        raise Thor::Error,
              "#{result.differences.size} structural difference(s) between " \
              "short-form #{root.id} and longform #{result.longform_name}"
      rescue Expressir::Express::Equivalence::InputError => e
        raise Thor::Error, e.message
      end

      private

      def extract_extenders
        value = (options[:extenders] || "all").to_s
        unless %w[all none].include?(value)
          raise Thor::Error, "extenders must be one of: all, none"
        end

        value.to_sym
      end

      def prune?
        options[:prune].nil? || options[:prune]
      end

      def short_form(path)
        unless File.file?(path)
          raise Thor::Error, "file not found: #{path}"
        end

        files = Expressir::Commands::ParityInputs.closure_paths(
          path, manifest: options[:manifest], stepmod: options[:stepmod]
        ).select { |file| File.exist?(file) }
        repository = Expressir::Express::Parser.from_files(
          files, skip_references: true, max_processes: 1
        )
        declared = File.read(path)[/^SCHEMA\s+(\w+)/i, 1]
        requested = options[:schema]
        root = if requested
                 repository.schemas.find do |schema|
                   schema.id.safe_downcase == requested.to_s.safe_downcase
                 end
               else
                 repository.schemas.find do |schema|
                   schema.id.safe_downcase == declared.to_s.safe_downcase
                 end
               end
        if requested && !root
          raise Thor::Error, "schema '#{requested}' not found in input"
        end

        root ||= repository.schemas.first
        unless root
          raise Thor::Error,
                "schema for #{path} not found in closure"
        end
        [root, repository]
      end

      def longform_for(root, repository, longform_path)
        if longform_path
          unless File.file?(longform_path)
            raise Thor::Error, "file not found: #{longform_path}"
          end

          return Expressir::Express::Parser.from_file(
            longform_path, skip_references: true
          )
        end

        extenders = extract_extenders
        name = options[:longform_name] || "#{root.id}_lf"
        native = engine_option
        Expressir::Express::Shtolo.new(
          root, repository,
          longform_name: name,
          extenders: extenders,
          prune: prune?,
          typeof: options[:typeof] ? true : false,
          native: native
        ).flatten.schema
      rescue NotImplementedError => e
        raise Thor::Error, e.message
      end

      def engine_option
        value = (options[:engine] || "auto").to_s
        unless ENGINES.include?(value)
          raise Thor::Error, "engine must be one of: #{ENGINES.join(', ')}"
        end

        case value
        when "ruby" then false
        when "native" then true
        end
      end

      def format_option
        value = (options[:format] || "text").to_s
        unless FORMATS.include?(value)
          raise Thor::Error, "unsupported format '#{options[:format]}' " \
                             "(expected: #{FORMATS.join(', ')})"
        end
        value
      end

      def emit(result)
        document = case format_option
                   when "json" then JSON.pretty_generate(result.to_h)
                   else result.report
                   end
        if options[:output]
          File.write(options[:output], "#{document}\n")
          say "equivalence report written to #{options[:output]}"
        else
          say document
        end
      end
    end
  end
end
