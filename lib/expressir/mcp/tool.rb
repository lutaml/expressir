# frozen_string_literal: true

module Expressir
  module Mcp
    # Base class for an MCP tool: a name, a description, a JSON Schema
    # for its arguments and a `perform` implementation returning a JSON
    # serializable Hash.
    class Tool
      class << self
        attr_reader :tool_name, :tool_description, :tool_schema

        def define(name:, description:, schema:)
          @tool_name = name
          @tool_description = description
          @tool_schema = schema
        end
      end

      def name
        self.class.tool_name
      end

      def description
        self.class.tool_description
      end

      def input_schema
        self.class.tool_schema
      end

      # The tools/list entry for this tool.
      def descriptor
        {
          "name" => name,
          "description" => description,
          "inputSchema" => input_schema,
        }
      end

      def call(arguments)
        perform(arguments.is_a?(Hash) ? arguments : {})
      end

      private

      def perform(_arguments)
        raise NotImplementedError, "#{self.class.name}#perform is not implemented"
      end
    end
  end
end
