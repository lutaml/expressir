# frozen_string_literal: true

require "json"
require "yaml"

module Expressir
  module HttpApi
    # Loads the committed OpenAPI 3.1 contract (docs/openapi.yaml) and
    # serves it as deterministic JSON at GET /openapi.json. The document
    # is the single committed contract; the served JSON is generated
    # from it, so the two cannot drift.
    class OpenApi
      DEFAULT_PATH = File.expand_path("../../../docs/openapi.yaml", __dir__)

      attr_reader :path, :document

      def self.load(path = DEFAULT_PATH)
        new(path)
      end

      def initialize(path = DEFAULT_PATH)
        @path = path
        @document = YAML.safe_load_file(path)
        validate_document!
        @json = JSON.generate(@document)
      rescue Errno::ENOENT
        raise Expressir::FileNotFoundError.new(path, file_type: "OpenAPI document")
      end

      # The document serialized once to deterministic JSON.
      def to_json(*_args)
        @json
      end

      private

      def validate_document!
        unless @document.is_a?(Hash) &&
            @document["openapi"].to_s.start_with?("3.1")
          raise Expressir::ValidationError,
                "OpenAPI document at #{@path} must declare openapi 3.1.x"
        end
        unless @document["info"].is_a?(Hash) && @document["paths"].is_a?(Hash)
          raise Expressir::ValidationError,
                "OpenAPI document at #{@path} must declare info and paths"
        end
      end
    end
  end
end
