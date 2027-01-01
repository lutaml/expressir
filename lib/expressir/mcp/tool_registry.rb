# frozen_string_literal: true

module Expressir
  module Mcp
    # The tool catalog of one server instance: instantiates every tool
    # (stateful tools such as `session` keep their state per registry)
    # and turns a tool call into an MCP CallToolResult.
    class ToolRegistry
      TOOL_CLASSES = [
        Tools::ParseSchema,
        Tools::Check,
        Tools::Format,
        Tools::ValidatePopulation,
        Tools::ValidatePopulationSemantic,
        Tools::TypePopulation,
        Tools::Xref,
        Tools::Compare,
        Tools::Patch,
        Tools::Interop,
        Tools::Evaluate,
        Tools::P28,
        Tools::Remarks,
        Tools::Session,
        Tools::SchemaInventory,
        Tools::Coverage,
        Tools::ConcatSchema,
        Tools::FlattenSchema,
        Tools::SliceSchema,
        Tools::Migrate,
        Tools::DecomposeSchema,
        Tools::CheckEquivalence,
        Tools::LspSymbols,
        Tools::LspInventory,
        Tools::LspRenameEdits,
      ].freeze

      def initialize
        @tools = {}
        TOOL_CLASSES.each do |klass|
          tool = klass.new
          @tools[tool.name] = tool
        end
      end

      def names
        @tools.keys
      end

      def tool?(name)
        @tools.key?(name.to_s)
      end

      def tool(name)
        @tools[name.to_s]
      end

      # The tools/list payload: descriptors in catalog order.
      def list
        @tools.values.map(&:descriptor)
      end

      # Executes a known tool and returns the MCP CallToolResult hash.
      # Tool input and engine failures become `isError: true` results;
      # the server never sees them as JSON-RPC errors.
      def call(name, arguments)
        tool = @tools.fetch(name.to_s)
        result = tool.call(arguments || {})
        success_result(result)
      rescue StandardError => e
        error_result(e)
      end

      private

      def success_result(result)
        {
          "content" => [{
            "type" => "text",
            "text" => JSON.generate(result),
          }],
        }
      end

      def error_result(error)
        message = if error.is_a?(ToolError)
                    error.message
                  else
                    "#{error.class}: #{error.message}"
                  end
        {
          "content" => [{ "type" => "text", "text" => message }],
          "isError" => true,
        }
      end
    end
  end
end
