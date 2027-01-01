require "etc"

module Expressir
  module Commands
    class Base
      attr_reader :options

      def initialize(options = {})
        @options = options
      end

      # The parallel-parse worker count for the validate family: the
      # explicit --jobs value, or every core (issue #584). The
      # ParallelFiles facility degrades to sequential where fork is
      # unavailable (e.g. Windows).
      def jobs_count
        jobs = options[:jobs]
        return jobs if jobs.is_a?(Integer) && jobs >= 1

        Etc.nprocessors
      end

      # Common utilities that all commands might need
      def say(message)
        # Use instance variable for testability - if output is set, use it
        if defined?(@output) && @output
          @output.puts(message)
        else
          puts(message)
        end
      end

      def exit_with_error(message, _exit_code = 1)
        raise Expressir::CommandError.new(message)
      end

      # Write a command's rendered output to --output when given,
      # otherwise to stdout (the convention of the export/listing
      # commands).
      def write_output(content)
        if options[:output]
          File.write(options[:output], content)
          say "written to #{options[:output]}"
        else
          $stdout.write(content)
        end
      end

      # Raise a clean CLI error when an input path is missing.
      def ensure_file!(path, label: "file")
        return if path && File.file?(path)

        raise Thor::Error, "expressir: #{label} not found: #{path}"
      end

      # The --dialect option validated against the supported ISO 10303-11
      # editions; raises a clean CLI error for an unknown value.
      def dialect_option
        Expressir::Express::Dialect.normalize(options[:dialect])
      rescue Expressir::InvalidOptionError => e
        raise Thor::Error, e.message
      end
    end
  end
end
