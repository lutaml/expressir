# frozen_string_literal: true

module Expressir
  module HttpApi
    # A complete HTTP response: status code, headers and body text.
    class Response
      attr_reader :status, :headers, :body

      def initialize(status: 200, headers: {}, body: "")
        @status = status
        @headers = headers
        @body = body
      end
    end
  end
end
