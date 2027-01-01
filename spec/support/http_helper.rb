# frozen_string_literal: true

require "json"
require "net/http"
require "socket"

module Expressir
  # Helpers for the HTTP service-tier specs: start a real
  # Expressir::HttpApi::Server on an ephemeral loopback port, stop it
  # gracefully, and talk to it over real sockets (Net::HTTP for normal
  # requests, TCPSocket for raw HTTP framing and SSE).
  module HttpSpecHelper
    StartedServer = Struct.new(:server, :thread, keyword_init: true)

    HttpResult = Struct.new(:status, :headers, :body, keyword_init: true) do
      def json
        JSON.parse(body)
      end

      def header(name)
        Array(headers[name.to_s.downcase]).first
      end
    end

    def start_http_server(handler:, **)
      server = Expressir::HttpApi::Server.new(
        handler: handler, host: "127.0.0.1", port: 0, **,
      )
      server.bind
      thread = Thread.new { server.serve }
      StartedServer.new(server: server, thread: thread)
    end

    def stop_http_server(started)
      started.server.stop
      started.thread.join(5)
    end

    def http_request(port, method, path, body: nil, headers: {})
      klass = {
        "GET" => Net::HTTP::Get,
        "HEAD" => Net::HTTP::Head,
        "POST" => Net::HTTP::Post,
        "DELETE" => Net::HTTP::Delete,
      }.fetch(method)
      request = klass.new(path)
      headers.each { |name, value| request[name] = value }
      unless body.nil?
        request["Content-Type"] ||= "application/json"
        request.body = body.is_a?(String) ? body : JSON.generate(body)
      end
      response = Net::HTTP.new("127.0.0.1", port, nil).request(request)
      HttpResult.new(
        status: response.code.to_i,
        headers: response.to_hash,
        body: response.body.to_s,
      )
    end

    def http_get(port, path, headers: {})
      http_request(port, "GET", path, headers: headers)
    end

    def http_head(port, path, headers: {})
      http_request(port, "HEAD", path, headers: headers)
    end

    def http_post(port, path, body = nil, headers: {})
      http_request(port, "POST", path, body: body, headers: headers)
    end

    def http_delete(port, path, headers: {})
      http_request(port, "DELETE", path, headers: headers)
    end

    # Sends raw bytes and reads until EOF or the read deadline; returns
    # the raw response text (headers + body).
    def raw_exchange(port, request_text, timeout: 5)
      socket = TCPSocket.new("127.0.0.1", port)
      socket.write(request_text)
      read_until_eof(socket, timeout)
    ensure
      begin
        socket&.close
      rescue IOError, SystemCallError
        nil
      end
    end

    def read_until_eof(socket, timeout)
      data = +""
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      loop do
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        break if remaining <= 0

        ready = socket.wait_readable(remaining)
        break unless ready

        chunk = socket.read_nonblock(4096, exception: false)
        break if chunk.nil?
        next if chunk == :wait_readable

        data << chunk
      end
      data
    end

    # Parses a raw HTTP/1.1 response into status, headers and body.
    def parse_raw_response(text)
      head, body = text.split("\r\n\r\n", 2)
      lines = head.to_s.split("\r\n")
      status = lines.first.to_s.split[1].to_i
      headers = lines.drop(1).to_h do |line|
        name, value = line.split(":", 2)
        [name.to_s.downcase, value.to_s.strip]
      end
      { status: status, headers: headers, body: body.to_s }
    end
  end
end
