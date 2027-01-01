# frozen_string_literal: true

require "yaml"

module Expressir
  module Profiles
    # One vertical profile manifest: target standards and roadmap, the
    # ordered checks the runner executes, the expected artifacts, the
    # honest boundaries of what the profile does not certify, and the
    # fixture/corpus hooks. A read-only view over the YAML document.
    class Manifest
      REQUIRED_KEYS = %w[id title dialect checks artifacts boundaries].freeze

      attr_reader :id, :title, :summary, :dialect, :standards, :roadmap,
                  :checks, :artifacts, :boundaries, :fixtures, :corpus, :path

      def self.load_file(path)
        data = YAML.safe_load_file(path, aliases: false)
        new(data, path: path.to_s)
      end

      def initialize(data, path: nil)
        unless data.is_a?(Hash)
          raise Expressir::Error, "profile manifest #{path} is not a mapping"
        end

        missing = REQUIRED_KEYS - data.keys
        unless missing.empty?
          raise Expressir::Error,
                "profile manifest #{path} is missing: #{missing.join(', ')}"
        end

        @path = path
        @id = data["id"].to_s
        @title = data["title"].to_s
        @summary = data["summary"].to_s
        @dialect = data["dialect"]&.to_s
        @standards = Array(data["standards"])
        @roadmap = Array(data["roadmap"])
        @checks = Array(data["checks"])
        @artifacts = Array(data["artifacts"])
        @boundaries = Array(data["boundaries"]).map(&:to_s)
        @fixtures = data["fixtures"].is_a?(Hash) ? data["fixtures"] : {}
        @corpus = data["corpus"].is_a?(Hash) ? data["corpus"] : {}
      end

      def check_ids
        checks.filter_map { |check| check["id"] }
      end

      def standard_ids
        standards.filter_map { |standard| standard["id"] }
      end

      def fixture_schemas
        Array(fixtures["schemas"]).map(&:to_s)
      end

      def fixture_populations
        Array(fixtures["populations"]).map(&:to_s)
      end

      def corpus_env
        corpus["env"]&.to_s
      end

      def corpus_description
        corpus["description"]&.to_s
      end
    end
  end
end
