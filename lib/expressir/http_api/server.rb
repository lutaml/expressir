# frozen_string_literal: true

require "json"
require "openssl"
require "timeout"

module Expressir
  module HttpApi
    # A dependency-free HTTP/1.1 server on Ruby's stdlib TCPServer.
    #
    # One request per connection (responses always carry
    # `Connection: close`), one thread per connection. The server
    # enforces body-size limits, read and execution timeouts, Origin
    # validation and bearer-token authentication (a single token, or a
    # token-to-tenant map for the hosted service), optional per-tenant
    # rate limiting, then delegates to a handler object whose
    # `#call(request)` returns a Response (or a Stream for server-pushed
    # SSE). No wall-clock time is written to responses, so identical
    # requests yield identical response bytes.
    class Server
      DEFAULT_HOST = "127.0.0.1"
      DEFAULT_PORT = 8080
      DEFAULT_MAX_BODY = 10 * 1024 * 1024
      DEFAULT_TIMEOUT = 60
      DEFAULT_SHUTDOWN_TIMEOUT = 5
      POLL_INTERVAL = 0.25
      REQUEST_LINE_LIMIT = 8192
      HEADER_LINE_LIMIT = 16_384
      MAX_HEADERS = 100
      MAX_HEADER_BYTES = 64 * 1024
      CHUNK_LINE_LIMIT = 1024
      LOCAL_ORIGIN = %r{\Ahttps?://(?:localhost|127\.0\.0\.1|\[::1\])(?::\d+)?\z}i
      REASON_PHRASES = {
        200 => "OK",
        202 => "Accepted",
        204 => "No Content",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        406 => "Not Acceptable",
        408 => "Request Timeout",
        413 => "Content Too Large",
        415 => "Unsupported Media Type",
        422 => "Unprocessable Content",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        504 => "Gateway Timeout",
        505 => "HTTP Version Not Supported",
      }.freeze

      attr_reader :host, :port, :max_body

      # rubocop:disable Metrics/ParameterLists -- the server options are
      # independent keyword settings (bind, limits, timeouts, auth).
      def initialize(handler:, host: DEFAULT_HOST, port: DEFAULT_PORT,
                     max_body: DEFAULT_MAX_BODY,
                     read_timeout: DEFAULT_TIMEOUT,
                     request_timeout: DEFAULT_TIMEOUT,
                     token: nil, tokens: nil, rate_limiter: nil,
                     allowed_origins: [], public_paths: [],
                     shutdown_timeout: DEFAULT_SHUTDOWN_TIMEOUT)
        unless handler.respond_to?(:call)
          raise ArgumentError, "handler must respond to #call"
        end

        @handler = handler
        @host = host.to_s.empty? ? DEFAULT_HOST : host.to_s
        @port = Integer(port)
        @max_body = Integer(max_body)
        @read_timeout = normalize_timeout(read_timeout)
        @request_timeout = normalize_timeout(request_timeout)
        @token = token.to_s.empty? ? nil : token.to_s
        @tokens = normalize_tokens(tokens)
        unless rate_limiter.nil? || rate_limiter.is_a?(RateLimiter)
          raise ArgumentError, "rate_limiter must be an Expressir::HttpApi::RateLimiter"
        end

        @rate_limiter = rate_limiter
        @allowed_origins = Array(allowed_origins).map(&:to_s)
        @public_paths = Array(public_paths).map(&:to_s)
        @shutdown_timeout = shutdown_timeout.to_f
        @stop = false
        @listener = nil
        @threads = []
        @threads_mutex = Mutex.new
      end
      # rubocop:enable Metrics/ParameterLists

      # Binds the listening socket (port 0 resolves to an ephemeral
      # port readable via #port) and returns self.
      def bind
        return self if @listener

        @listener = TCPServer.new(@host, @port)
        @port = @listener.addr[1]
        self
      end

      # The base URL of the bound server, e.g. http://127.0.0.1:8080.
      def url
        display_host = @host.include?(":") ? "[#{@host}]" : @host
        "http://#{display_host}:#{@port}"
      end

      # Runs the accept loop until #stop / #interrupt (or a closed
      # listener); joins in-flight connection threads, then returns.
      def serve
        bind unless @listener || @stop
        until @stop
          listener = @listener
          break unless listener

          ready = accept_ready(listener)
          break if ready == :stop
          next if ready == :wait_readable

          client = accept_client(listener)
          break if client == :stop
          next if client == :wait_readable

          spawn_connection(client)
        end
        nil
      ensure
        close_listener
        drain_connections
      end

      # Trap-safe graceful shutdown signal: only sets a flag; the accept
      # loop notices it within POLL_INTERVAL and open SSE streams within
      # POLL_INTERVAL as well.
      def interrupt
        @stop = true
      end

      # Stops the server promptly: flags the stop and closes the
      # listening socket so a blocked accept loop wakes immediately.
      def stop
        @stop = true
        close_listener
        self
      end

      def stopped?
        @stop
      end

      private

      def normalize_timeout(value)
        return nil if value.nil?

        seconds = Float(value)
        raise ArgumentError, "timeout must be zero or positive" if seconds.negative?

        seconds.zero? ? nil : seconds
      end

      # Waits for an incoming connection; :stop when stopping or the
      # listener is closed. Not called from a signal handler.
      def accept_ready(listener)
        return :ready if listener.wait_readable(POLL_INTERVAL)

        :wait_readable
      rescue IOError, SystemCallError
        :stop
      end

      def accept_client(listener)
        client = listener.accept_nonblock(exception: false)
        return :stop if client == :wait_readable && @stop

        client
      rescue IOError, SystemCallError
        :stop
      end

      def close_listener
        listener = @listener
        @listener = nil
        listener.close if listener && !listener.closed?
      rescue IOError, SystemCallError
        nil
      end

      def spawn_connection(client)
        @threads_mutex.synchronize do
          @threads << Thread.new(client) { |socket| connection_thread(socket) }
        end
      end

      def connection_thread(socket)
        handle_connection(socket)
      rescue StandardError
        nil
      ensure
        begin
          socket.close unless socket.closed?
        rescue StandardError
          nil
        end
        @threads_mutex.synchronize { @threads.delete(Thread.current) }
      end

      def drain_connections
        threads = @threads_mutex.synchronize { @threads.dup }
        return if threads.empty?

        deadline = monotonic + @shutdown_timeout
        threads.each do |thread|
          remaining = deadline - monotonic
          break if remaining <= 0

          thread.join(remaining)
        end
        leftover = @threads_mutex.synchronize { @threads.dup }
        leftover.each(&:kill)
        leftover.each { |thread| thread.join(0.5) }
      end

      def handle_connection(client)
        client.timeout = @read_timeout if @read_timeout
        request = read_request(client)
        return if request.nil?

        response = dispatch(request)
        write_response(client, response, head: request.method == "HEAD")
      rescue HttpApi::Error => e
        write_error_response(client, e)
      rescue IO::TimeoutError, Errno::ETIMEDOUT
        write_error_response(client, Error.request_timeout(@read_timeout))
      rescue IOError, SystemCallError
        nil
      end

      def write_error_response(client, error)
        write_response(client, error_response(error), head: false)
      rescue IOError, SystemCallError
        nil
      end

      def dispatch(request)
        check_origin(request)
        check_auth(request)
        limit = check_rate_limit(request)
        response = execute_handler(request)
        unless response.is_a?(Response) || response.is_a?(Stream)
          raise Error.internal("handler returned an invalid response")
        end

        apply_response_headers(response, request, limit)
        response
      rescue HttpApi::Error
        raise
      rescue Timeout::Error
        raise Error.execution_timeout(@request_timeout)
      rescue StandardError => e
        raise Error.internal("#{e.class}: #{e.message}")
      end

      def execute_handler(request)
        if @request_timeout
          Timeout.timeout(@request_timeout) { @handler.call(request) }
        else
          @handler.call(request)
        end
      end

      def check_origin(request)
        origin = request.header("origin")
        return if origin.nil? || origin.empty?
        return if origin_allowed?(origin)

        raise Error.forbidden_origin(origin)
      end

      def origin_allowed?(origin)
        origin.match?(LOCAL_ORIGIN) || @allowed_origins.include?(origin)
      end

      def check_auth(request)
        return if @public_paths.include?(request.path)

        if !@tokens.empty?
          tenant = match_tenant(bearer_token(request.header("authorization")))
          raise Error.unauthorized unless tenant

          request.tenant = tenant
          return
        end

        token = @token
        return unless token

        supplied = bearer_token(request.header("authorization"))
        return if supplied && secure_compare(supplied, token)

        raise Error.unauthorized
      end

      def match_tenant(supplied)
        return nil if supplied.nil? || supplied.empty?

        matched = nil
        @tokens.each do |token, tenant|
          matched = tenant if secure_compare(supplied, token)
        end
        matched
      end

      def check_rate_limit(request)
        return nil unless @rate_limiter

        result = @rate_limiter.check(rate_limit_key(request))
        return result if result.allowed?

        raise Error.rate_limited(
          result.retry_after, limit: result.limit,
                              remaining: result.remaining,
                              reset: result.reset_after
        )
      end

      def rate_limit_key(request)
        tenant = request.tenant
        return "tenant:#{tenant}" if tenant

        address = request.remote_addr.to_s
        address.empty? ? "anonymous" : "ip:#{address}"
      end

      def apply_response_headers(response, request, limit)
        headers = response.headers
        if request.tenant
          headers["X-Expressir-Tenant"] = request.tenant.to_s
        end
        return unless limit

        headers["RateLimit-Limit"] = limit.limit.to_s
        headers["RateLimit-Remaining"] = limit.remaining.to_s
        headers["RateLimit-Reset"] = limit.reset_after.to_s
      end

      def normalize_tokens(tokens)
        return [] if tokens.nil?

        unless tokens.is_a?(Hash)
          raise ArgumentError, "tokens must be a Hash of token => tenant"
        end

        tokens.filter_map do |token, tenant|
          value = token.to_s
          next if value.empty?

          [value, tenant.nil? || tenant.to_s.empty? ? "default" : tenant.to_s]
        end
      end

      def bearer_token(header)
        match = /\ABearer\s+(.+)\z/i.match(header.to_s.strip)
        match && match[1].strip
      end

      def secure_compare(left, right)
        return false unless left.bytesize == right.bytesize

        OpenSSL.fixed_length_secure_compare(left, right)
      end

      def read_request(client)
        line = read_line(client, REQUEST_LINE_LIMIT, "request line")
        return nil if line.nil? || line.empty?

        method, target, version = line.split(" ", 3)
        validate_request_line(method, target, version)
        path, query = target.split("?", 2)
        headers = read_headers(client)
        handle_continue(client, headers)
        body = read_body(client, headers)
        Request.new(
          method: method, path: path, query: query, version: version,
          headers: headers, body: body,
          remote_addr: remote_address(client)
        )
      end

      def validate_request_line(method, target, version)
        unless method && target && version
          raise Error.bad_request("Malformed request line")
        end
        unless method.match?(/\A[A-Z]+\z/)
          raise Error.bad_request("Unsupported HTTP method")
        end
        unless %w[HTTP/1.1 HTTP/1.0].include?(version)
          raise Error.new(status: 505,
                          code: "http_version_not_supported",
                          message: "Unsupported HTTP version: #{version}")
        end
        return if target.start_with?("/")

        raise Error.bad_request("Request target must be origin-form")
      end

      def read_line(client, limit, label = "header")
        line = client.gets("\n", limit)
        return nil if line.nil?
        unless line.end_with?("\n")
          raise Error.headers_too_large("#{label} is too long")
        end

        line.delete_suffix("\n").delete_suffix("\r")
      end

      def read_headers(client)
        headers = {}
        total = 0
        loop do
          line = read_line(client, HEADER_LINE_LIMIT)
          raise Error.bad_request("Unexpected end of headers") if line.nil?
          break if line.empty?

          total += line.bytesize
          if total > MAX_HEADER_BYTES || headers.size >= MAX_HEADERS
            raise Error.headers_too_large
          end

          name, value = parse_header(line)
          key = name.downcase
          cleaned = value.strip
          headers[key] = headers.key?(key) ? "#{headers[key]}, #{cleaned}" : cleaned
        end
        headers
      end

      def parse_header(line)
        name, value = line.split(":", 2)
        unless value && name.match?(/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/)
          raise Error.bad_request("Malformed header line")
        end

        [name, value]
      end

      def handle_continue(client, headers)
        return unless headers["expect"].to_s.downcase == "100-continue"

        client.write("HTTP/1.1 100 Continue\r\n\r\n")
      end

      def read_body(client, headers)
        encoding = headers["transfer-encoding"].to_s.downcase
        unless encoding.empty?
          codings = encoding.split(",").map(&:strip)
          if codings.include?("chunked")
            if headers.key?("content-length")
              raise Error.bad_request("Both Transfer-Encoding and Content-Length supplied")
            end

            return read_chunked_body(client)
          end
          raise Error.new(status: 501, code: "not_implemented",
                          message: "Unsupported Transfer-Encoding: #{encoding}")
        end

        length_header = headers["content-length"]
        return "" if length_header.nil?

        value = length_header.strip
        unless value.match?(/\A\d+\z/)
          raise Error.bad_request("Invalid Content-Length header")
        end

        length = Integer(value, 10)
        raise Error.payload_too_large(@max_body) if length > @max_body

        read_exact(client, length).force_encoding(Encoding::UTF_8)
      end

      def read_exact(client, length)
        data = +"".b
        while data.bytesize < length
          chunk = client.read(length - data.bytesize)
          break if chunk.nil?

          data << chunk
        end
        if data.bytesize < length
          raise Error.bad_request("Request body ended early")
        end

        data
      end

      def read_chunked_body(client)
        body = +"".b
        loop do
          line = read_line(client, CHUNK_LINE_LIMIT, "chunk size")
          raise Error.bad_request("Malformed chunked body") if line.nil?

          size = Integer(line.split(";", 2).first.to_s.strip, 16, exception: false)
          raise Error.bad_request("Malformed chunk size") if size.nil? || size.negative?

          if size.zero?
            read_trailers(client)
            break
          end
          raise Error.payload_too_large(@max_body) if body.bytesize + size > @max_body

          body << read_exact(client, size)
          terminator = read_line(client, 8, "chunk terminator")
          unless terminator == ""
            raise Error.bad_request("Malformed chunk terminator")
          end
        end
        body.force_encoding(Encoding::UTF_8)
      end

      def read_trailers(client)
        total = 0
        loop do
          line = read_line(client, HEADER_LINE_LIMIT, "trailer")
          raise Error.bad_request("Malformed chunked trailers") if line.nil?
          break if line.empty?

          total += line.bytesize
          raise Error.headers_too_large("chunk trailers are too large") if total > MAX_HEADER_BYTES
        end
      end

      def remote_address(client)
        client.remote_address.ip_address
      rescue StandardError
        nil
      end

      def error_response(error)
        payload = { "error" => { "code" => error.code, "message" => error.message } }
        Response.new(
          status: error.status,
          headers: { "Content-Type" => "application/json; charset=utf-8" }
              .merge(error.headers),
          body: JSON.generate(payload),
        )
      end

      def write_response(client, response, head: false)
        if response.is_a?(Stream)
          write_stream(client, response)
          return
        end

        body = response.body.to_s
        headers = response.headers.dup
        headers["Content-Length"] = body.bytesize.to_s unless headers.key?("Content-Length")
        headers["X-Content-Type-Options"] ||= "nosniff"
        headers["Connection"] = "close"
        if body.empty?
          headers.delete("Content-Type") unless response.headers.key?("Content-Type")
        else
          headers["Content-Type"] ||= "application/json; charset=utf-8"
        end
        client.write(head_line(response.status, headers))
        client.write(body) unless head || body.empty?
        client.flush
      end

      def write_stream(client, stream)
        headers = stream.headers.dup
        headers["X-Content-Type-Options"] ||= "nosniff"
        headers["Connection"] = "close"
        client.write(head_line(stream.status, headers))
        client.flush
        client.timeout = nil
        stream.stream(client, self)
      rescue IOError, SystemCallError
        nil
      end

      def head_line(status, headers)
        reason = REASON_PHRASES.fetch(status, "Status")
        lines = ["HTTP/1.1 #{status} #{reason}\r\n"]
        headers.each do |name, value|
          lines << "#{name}: #{value}\r\n" unless value.nil?
        end
        lines << "\r\n"
        lines.join
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
