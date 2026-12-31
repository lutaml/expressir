# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "json"
require "stringio"

RSpec.describe Expressir::Commands::Mcp do
  def run_mcp_cli(input)
    output = StringIO.new
    original_stdin = $stdin
    original_stdout = $stdout
    $stdin = input
    $stdout = output
    begin
      Expressir::Cli.start(["mcp"])
    ensure
      $stdin = original_stdin
      $stdout = original_stdout
    end
    output.string
  end

  it "is listed in the CLI help" do
    out = capture_stdout { Expressir::Cli.start(["help"]) }
    mcp_line = out.lines.find { |line| line.match?(/\bmcp\b/) }
    aggregate_failures do
      expect(mcp_line).not_to be_nil
      expect(mcp_line).to include("#")
      expect(mcp_line).to include("Model")
    end
  end

  it "serves MCP requests from stdin through the CLI" do
    messages = [
      JSON.generate(
        "jsonrpc" => "2.0", "id" => 1, "method" => "initialize",
        "params" => { "protocolVersion" => "2025-03-26" }
      ),
      JSON.generate("jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"),
    ]
    output = run_mcp_cli(StringIO.new("#{messages.join("\n")}\n"))
    lines = output.lines.map { |line| JSON.parse(line) }
    aggregate_failures do
      expect(lines.size).to eq(2)
      expect(lines[0].dig("result", "serverInfo", "name")).to eq("expressir")
      expect(lines[1].dig("result", "tools").size).to be >= 21
    end
  end
end
