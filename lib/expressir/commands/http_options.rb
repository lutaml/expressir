# frozen_string_literal: true

require "ipaddr"
require "socket"
require "thor"

module Expressir
  module Commands
    # Shared option resolution for the two HTTP entry points
    # (`expressir serve` and `expressir mcp --http`): host, port,
    # max-body and timeout validation, bearer-token resolution from the
    # environment, Origin allow-list parsing, the non-loopback warning,
    # HttpApi::Server construction and signal-driven graceful shutdown.
    module HttpOptions
      DEFAULT_HOST = Expressir::HttpApi::Server::DEFAULT_HOST
      DEFAULT_MAX_BODY = Expressir::HttpApi::Server::DEFAULT_MAX_BODY
      DEFAULT_TIMEOUT = Expressir::HttpApi::Server::DEFAULT_TIMEOUT
      TOKEN_ENV = "EXPRESSIR_HTTP_TOKEN"
      ALLOW_ORIGIN_ENV = "EXPRESSIR_HTTP_ALLOW_ORIGIN"

      module_function

      # Builds (but does not bind) the HTTP server around `handler`.
      def build_server(options, handler:, default_port:, public_paths: [])
        host = host_option(options)
        port = port_option(options, default_port)
        max_body = positive_integer(
          option(options, :max_body), DEFAULT_MAX_BODY, "max-body"
        )
        timeout = timeout_option(option(options, :timeout))
        token = resolve_token(option(options, :token_env))
        origins = allowed_origins(option(options, :allow_origin))
        warn_non_loopback(host, token)

        Expressir::HttpApi::Server.new(
          handler: handler,
          host: host,
          port: port,
          max_body: max_body,
          read_timeout: timeout,
          request_timeout: timeout,
          token: token,
          allowed_origins: origins,
          public_paths: public_paths,
        )
      end

      # Binds the server, yields it (so the command can print its URL),
      # serves until SIGINT/SIGTERM, and restores the previous handlers.
      def run_server(server)
        begin
          server.bind
        rescue SystemCallError, SocketError => e
          raise Thor::Error,
                "cannot bind #{server.host}:#{server.port}: #{e.message}"
        end
        yield server if block_given?
        previous = install_signal_handlers(server)
        server.serve
      ensure
        restore_signal_handlers(previous)
      end

      def host_option(options)
        value = option(options, :host)
        return DEFAULT_HOST if value.nil? || value.to_s.strip.empty?

        value.to_s.strip
      end

      def port_option(options, default_port)
        value = option(options, :port)
        return default_port if value.nil?

        port = parse_integer(value, "port")
        unless port.between?(0, 65_535)
          raise Thor::Error,
                "invalid --port #{value.inspect}: must be between 0 and 65535"
        end
        port
      end

      def positive_integer(value, default, label)
        return default if value.nil?

        number = parse_integer(value, label)
        unless number.positive?
          raise Thor::Error, "invalid --#{label} #{value.inspect}: must be positive"
        end

        number
      end

      def timeout_option(value)
        return DEFAULT_TIMEOUT if value.nil?

        seconds = parse_number(value, "timeout")
        if seconds.negative?
          raise Thor::Error,
                "invalid --timeout #{value.inspect}: must be zero or positive"
        end
        seconds
      end

      def parse_integer(value, label)
        return value if value.is_a?(Integer)
        return value.to_i if value.is_a?(Numeric)

        Integer(value.to_s.strip, 10)
      rescue ArgumentError, TypeError
        raise Thor::Error, "invalid --#{label} #{value.inspect}: must be an integer"
      end

      def parse_number(value, label)
        return value.to_f if value.is_a?(Numeric)

        Float(value.to_s.strip)
      rescue ArgumentError, TypeError
        raise Thor::Error, "invalid --#{label} #{value.inspect}: must be a number"
      end

      # Resolves the required bearer token: the named environment
      # variable when --token-env is given (missing/empty is an error),
      # otherwise EXPRESSIR_HTTP_TOKEN when set. nil means no auth.
      def resolve_token(token_env)
        name = token_env.nil? ? "" : token_env.to_s.strip
        unless name.empty?
          value = ENV.fetch(name, nil)
          if value.nil? || value.empty?
            raise Thor::Error,
                  "environment variable #{name} (--token-env) is not set or empty"
          end

          return value
        end
        env_token = ENV.fetch(TOKEN_ENV, nil)
        env_token.nil? || env_token.empty? ? nil : env_token
      end

      def allowed_origins(value)
        raw = value.nil? ? "" : value.to_s
        raw = ENV[ALLOW_ORIGIN_ENV].to_s if raw.strip.empty?
        raw.split(",").map(&:strip).reject(&:empty?).uniq
      end

      def warn_non_loopback(host, token)
        return if loopback_host?(host) || token

        warn "expressir: warning: listening on non-loopback host #{host} " \
             "without bearer-token authentication; any client that can " \
             "reach this address can call the API (bind 127.0.0.1 or " \
             "configure --token-env)"
      end

      def loopback_host?(host)
        return true if host.casecmp?("localhost")

        IPAddr.new(host).loopback?
      rescue IPAddr::InvalidAddressError
        false
      end

      def option(options, key)
        return nil unless options.respond_to?(:key?)
        return options[key] if options.key?(key)
        return options[key.to_s] if options.key?(key.to_s)

        nil
      end

      def install_signal_handlers(server)
        %w[INT TERM].filter_map do |signal|
          next unless Signal.list.key?(signal)

          begin
            [signal, Signal.trap(signal) { server.interrupt }]
          rescue ArgumentError
            nil
          end
        end
      end

      def restore_signal_handlers(previous)
        Array(previous).each do |signal, handler|
          next if handler.nil?

          begin
            Signal.trap(signal, handler)
          rescue ArgumentError, TypeError
            nil
          end
        end
      end
    end
  end
end
