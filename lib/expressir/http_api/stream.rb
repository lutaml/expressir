# frozen_string_literal: true

module Expressir
  module HttpApi
    # A streaming HTTP response (used by the MCP Streamable HTTP GET SSE
    # stream): headers first, then a block that writes directly to the
    # client socket until it returns or the server stops.
    class Stream
      attr_reader :status, :headers

      def initialize(status: 200, headers: {}, &block)
        raise ArgumentError, "a stream body block is required" unless block

        @status = status
        @headers = headers
        @block = block
      end

      # Runs the streaming body with the client socket and the server
      # (which exposes #stopped? for graceful shutdown).
      def stream(io, server)
        @block.call(io, server)
      end
    end
  end
end
