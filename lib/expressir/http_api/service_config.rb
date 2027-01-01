# frozen_string_literal: true

require "yaml"

module Expressir
  module HttpApi
    # Deployment configuration for the hosted validation service
    # (expressir#1098), loaded from the YAML file passed to
    # `expressir serve --config FILE` (or EXPRESSIR_SERVE_CONFIG).
    #
    #   hosted: true
    #   server:
    #     host: 0.0.0.0
    #     port: 8080
    #     max_body: 2097152
    #     timeout: 60
    #     allowed_origins: []
    #   auth:
    #     tokens:
    #       - tenant: demo
    #         token_env: EXPRESSIR_TOKEN_DEMO
    #   rate_limit:
    #     requests: 120
    #     window_seconds: 60
    #
    # Every section is optional; explicit CLI flags override the file.
    # Token secrets are read from token_env / token_file (or a literal
    # token for local development) and never echoed back.
    class ServiceConfig
      CONFIG_ENV = "EXPRESSIR_SERVE_CONFIG"
      TOP_LEVEL_KEYS = %w[server auth rate_limit hosted].freeze
      SERVER_KEYS = %w[host port max_body timeout allowed_origins].freeze
      AUTH_KEYS = %w[tokens].freeze
      TOKEN_KEYS = %w[tenant token token_env token_file].freeze
      RATE_LIMIT_KEYS = %w[requests window_seconds].freeze
      DEFAULT_TENANT = "default"

      # Raised for a missing, unreadable, malformed or invalid config
      # file; the CLI turns it into a Thor::Error.
      class ConfigError < Expressir::UsageError; end

      attr_reader :path, :server, :tokens, :rate_limit, :hosted

      # Loads the config named by --config, falling back to
      # EXPRESSIR_SERVE_CONFIG; nil when neither is set.
      def self.resolve(options)
        path = option(options, :config)
        path = ENV.fetch(CONFIG_ENV, nil) if path.nil? || path.to_s.strip.empty?
        return nil if path.nil? || path.to_s.strip.empty?

        load(path.to_s.strip)
      end

      def self.option(options, key)
        return nil unless options.respond_to?(:key?)
        return options[key] if options.key?(key)
        return options[key.to_s] if options.key?(key.to_s)

        nil
      end

      def self.load(path)
        unless File.file?(path)
          raise ConfigError, "config file not found: #{path}"
        end

        document = YAML.safe_load_file(path)
        new(document, path: path)
      rescue Psych::Exception => e
        raise ConfigError, "invalid YAML in config file #{path}: #{e.message}"
      rescue Errno::EACCES => e
        raise ConfigError, "cannot read config file #{path}: #{e.message}"
      end

      def initialize(document, path: nil)
        @path = path
        unless document.is_a?(Hash)
          raise ConfigError, "config file must contain a YAML mapping"
        end

        reject_unknown_keys!(document, TOP_LEVEL_KEYS, "config")
        @server = parse_server(document["server"])
        @tokens = parse_auth(document["auth"])
        @rate_limit = parse_rate_limit(document["rate_limit"])
        @hosted = parse_hosted(document["hosted"])
      end

      def hosted?
        @hosted
      end

      def allowed_origins
        Array(@server["allowed_origins"])
      end

      # The shared token-bucket limiter, or nil when rate_limit is not set.
      def rate_limiter
        return nil unless @rate_limit

        @rate_limiter ||= RateLimiter.new(
          requests: @rate_limit["requests"],
          window_seconds: @rate_limit["window_seconds"],
        )
      end

      private

      def reject_unknown_keys!(hash, allowed, context)
        unknown = hash.keys.map(&:to_s) - allowed
        return if unknown.empty?

        raise ConfigError,
              "unknown #{context} key(s): #{unknown.sort.join(', ')} " \
              "(expected: #{allowed.join(', ')})"
      end

      def parse_server(value)
        return {} if value.nil?
        unless value.is_a?(Hash)
          raise ConfigError, "server must be a mapping"
        end

        reject_unknown_keys!(value, SERVER_KEYS, "server")
        result = {}
        result["host"] = parse_host(value["host"]) if value.key?("host")
        result["port"] = parse_port(value["port"]) if value.key?("port")
        result["max_body"] = parse_positive_integer(value["max_body"], "server.max_body") if value.key?("max_body")
        result["timeout"] = parse_timeout(value["timeout"]) if value.key?("timeout")
        if value.key?("allowed_origins")
          result["allowed_origins"] = parse_origins(value["allowed_origins"])
        end
        result
      end

      def parse_host(value)
        unless value.is_a?(String) && !value.strip.empty?
          raise ConfigError, "server.host must be a non-empty string"
        end

        value.strip
      end

      def parse_port(value)
        port = integer_value(value, "server.port")
        unless port.between?(0, 65_535)
          raise ConfigError, "server.port must be between 0 and 65535"
        end

        port
      end

      def parse_positive_integer(value, label)
        number = integer_value(value, label)
        raise ConfigError, "#{label} must be positive" unless number.positive?

        number
      end

      def integer_value(value, label)
        return value if value.is_a?(Integer)
        return Integer(value.to_s.strip, 10) if value.is_a?(String)

        raise ConfigError, "#{label} must be an integer"
      rescue ArgumentError
        raise ConfigError, "#{label} must be an integer"
      end

      def parse_timeout(value)
        seconds = if value.is_a?(Numeric)
                    value.to_f
                  elsif value.is_a?(String)
                    Float(value.strip)
                  end
        unless seconds&.finite? && !seconds.negative?
          raise ConfigError, "server.timeout must be zero or positive"
        end

        seconds
      rescue ArgumentError
        raise ConfigError, "server.timeout must be a number"
      end

      def parse_origins(value)
        unless value.is_a?(Array) &&
            value.all? { |item| item.is_a?(String) && !item.strip.empty? }
          raise ConfigError,
                "server.allowed_origins must be an array of non-empty strings"
        end

        value.map(&:strip)
      end

      def parse_auth(value)
        return {} if value.nil?
        unless value.is_a?(Hash)
          raise ConfigError, "auth must be a mapping"
        end

        reject_unknown_keys!(value, AUTH_KEYS, "auth")
        tokens = value["tokens"]
        unless tokens.is_a?(Array) && !tokens.empty?
          raise ConfigError, "auth.tokens must be a non-empty array"
        end

        parse_tokens(tokens)
      end

      def parse_tokens(entries)
        tokens = {}
        entries.each_with_index do |entry, index|
          label = "auth.tokens[#{index}]"
          unless entry.is_a?(Hash)
            raise ConfigError, "#{label} must be a mapping"
          end

          reject_unknown_keys!(entry, TOKEN_KEYS, label)
          token = resolve_token(entry, label)
          if tokens.key?(token)
            raise ConfigError, "#{label} repeats an earlier token value"
          end

          tokens[token] = parse_tenant(entry["tenant"], label)
        end
        tokens
      end

      def resolve_token(entry, label)
        sources = %w[token token_env token_file].select do |key|
          entry.key?(key) && !entry[key].nil?
        end
        unless sources.size == 1
          raise ConfigError,
                "#{label} must set exactly one of token, token_env or token_file"
        end

        source = sources.first
        case source
        when "token" then literal_token(entry["token"], label)
        when "token_env" then env_token(entry["token_env"], label)
        else file_token(entry["token_file"], label)
        end
      end

      def literal_token(value, label)
        unless value.is_a?(String) && !value.strip.empty?
          raise ConfigError, "#{label}.token must be a non-empty string"
        end

        value.strip
      end

      def env_token(variable, label)
        unless variable.is_a?(String) && !variable.strip.empty?
          raise ConfigError, "#{label}.token_env must be an environment variable name"
        end

        name = variable.strip
        value = ENV.fetch(name, nil)&.strip
        if value.nil? || value.empty?
          raise ConfigError,
                "environment variable #{name} (#{label}.token_env) is not set or empty"
        end
        value
      end

      def file_token(path, label)
        unless path.is_a?(String) && !path.strip.empty?
          raise ConfigError, "#{label}.token_file must be a file path"
        end

        file = path.strip
        unless File.file?(file)
          raise ConfigError, "#{label}.token_file not found: #{file}"
        end

        value = File.read(file).strip
        raise ConfigError, "#{label}.token_file is empty: #{file}" if value.empty?

        value
      end

      def parse_tenant(value, label)
        return DEFAULT_TENANT if value.nil?
        unless value.is_a?(String) && !value.strip.empty?
          raise ConfigError, "#{label}.tenant must be a non-empty string"
        end

        value.strip
      end

      def parse_rate_limit(value)
        return nil if value.nil?
        unless value.is_a?(Hash)
          raise ConfigError, "rate_limit must be a mapping"
        end

        reject_unknown_keys!(value, RATE_LIMIT_KEYS, "rate_limit")
        %w[requests window_seconds].each do |key|
          if value[key].nil?
            raise ConfigError, "rate_limit.#{key} is required"
          end
        end
        requests = integer_value(value["requests"], "rate_limit.requests")
        unless requests.positive?
          raise ConfigError, "rate_limit.requests must be a positive integer"
        end

        window = number_value(value["window_seconds"], "rate_limit.window_seconds")
        unless window.positive? && window.finite?
          raise ConfigError, "rate_limit.window_seconds must be a positive number"
        end

        { "requests" => requests, "window_seconds" => window }
      end

      def number_value(value, label)
        number = if value.is_a?(Numeric)
                   value.to_f
                 elsif value.is_a?(String)
                   Float(value.strip)
                 end
        raise ConfigError, "#{label} must be a number" unless number

        number
      rescue ArgumentError
        raise ConfigError, "#{label} must be a number"
      end

      def parse_hosted(value)
        return false if value.nil?
        unless [true, false].include?(value)
          raise ConfigError, "hosted must be true or false"
        end

        value
      end
    end
  end
end
