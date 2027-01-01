# frozen_string_literal: true

require "json"

module Expressir
  module Profiles
    # Deterministic renderer for a profile run report. The report data
    # carries no timestamps and uses repository-relative fixture paths,
    # so identical inputs render byte-identical JSON and text.
    class Report
      FORMATS = %w[text json].freeze

      attr_reader :data

      def initialize(data)
        @data = data
      end

      def passed?
        data.dig("summary", "status") == "passed"
      end

      def render(format = "text")
        case format.to_s.downcase
        when "json" then "#{JSON.pretty_generate(data)}\n"
        when "text" then text
        else
          raise Expressir::InvalidOptionError.new(
            "format", format, valid_options: FORMATS
          )
        end
      end

      private

      def text
        lines = []
        lines << "profile: #{data['profile']} — #{data['title']}"
        lines << "dialect: #{data['dialect']}" if data["dialect"]
        lines.concat(standard_lines)
        lines.concat(roadmap_lines)
        lines.concat(input_lines)
        lines.concat(check_lines)
        lines.concat(artifact_lines)
        lines.concat(boundary_lines)
        lines << summary_line
        "#{lines.join("\n")}\n"
      end

      def standard_lines
        return [] if data["standards"].empty?

        ["standards:"] + data["standards"].map do |standard|
          status = standard["status"] ? " [#{standard['status']}]" : ""
          reference = standard["reference"] ? " — #{standard['reference']}" : ""
          "  - #{standard['id']}#{status}: #{standard['title']}#{reference}"
        end
      end

      def roadmap_lines
        return [] if data["roadmap"].empty?

        ["roadmap:"] + data["roadmap"].map do |item|
          "  - #{item['id']}: #{item['title']} (#{item['status']})"
        end
      end

      def input_lines
        lines = ["inputs:"]
        lines << "  corpus: #{data['inputs']['corpus'] || '(none)'}"
        lines.concat(list_lines("schemas", data["inputs"]["schemas"]))
        lines.concat(list_lines("populations", data["inputs"]["populations"]))
        lines
      end

      def list_lines(label, entries)
        return ["  #{label}: (none)"] if entries.empty?

        ["  #{label}:"] + entries.map { |entry| "    - #{entry}" }
      end

      def check_lines
        ["checks:"] + data["checks"].flat_map { |check| check_block(check) }
      end

      def check_block(check)
        line = "  [#{check['status']}] #{check['id']} (#{check['kind']}): " \
               "#{check['description']}"
        unless check["status"] == "skipped"
          line += " — #{check['errors']} error(s), #{check['warnings']} warning(s)"
        end
        lines = [line]
        check["notes"].each { |note| lines << "    note: #{note}" }
        check["findings"].each do |finding|
          lines << "    [#{finding['severity']}] #{finding['id']}: " \
                   "#{finding['message']}"
        end
        lines
      end

      def artifact_lines
        lines = ["artifacts:"]
        if data["artifacts"].empty?
          lines << "  (none)"
        else
          data["artifacts"].each do |artifact|
            lines << "  - #{artifact['name']} (#{artifact['format']}, " \
                     "#{artifact['bytes']} bytes, sha256 #{artifact['sha256']})"
          end
        end
        lines
      end

      def boundary_lines
        return [] if data["boundaries"].empty?

        ["boundaries:"] + data["boundaries"].map { |line| "  - #{line}" }
      end

      def summary_line
        summary = data["summary"]
        "status: #{summary['status']} (#{summary['checks']} checks: " \
          "#{summary['passed']} passed, #{summary['failed']} failed, " \
          "#{summary['skipped']} skipped)"
      end
    end
  end
end
