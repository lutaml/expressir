# frozen_string_literal: true

require "json"

module Expressir
  module Mcp
    # The MCP stdio server: newline-delimited JSON-RPC 2.0 on the input
    # and output streams. Implements initialize, ping, tools/list and
    # tools/call; notifications (such as notifications/initialized) are
    # accepted silently. Tool execution errors are tool results with
    # `isError: true`; transport and dispatch errors are JSON-RPC errors.
    # Nothing is ever written to the output stream except protocol
    # messages: engine writes to $stdout during a tool call are routed to
    # $stderr.
    class Server
      INSTRUCTIONS = Protocol::INSTRUCTIONS

      def initialize(input: $stdin, output: $stdout, registry: ToolRegistry.new,
                     version: Expressir::Version::VERSION)
        @input = input
        @output = output
        @dispatcher = Dispatcher.new(
          registry: registry, version: version, redirect_stdout: true,
        )
      end

      # Runs the stdio loop until the input closes; returns the exit code.
      def run
        while (line = @input.gets)
          handle_line(line)
        end
        0
      rescue Interrupt
        0
      end

      private

      def handle_line(line)
        text = line.to_s.strip
        return if text.empty?

        response = @dispatcher.handle_text(text)
        write(response) if response
      end

      def write(message)
        @output.write(JSON.generate(message))
        @output.write("\n")
        @output.flush if @output.respond_to?(:flush)
      end
    end
  end
end
