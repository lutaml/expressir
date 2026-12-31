# frozen_string_literal: true

require "spec_helper"
require "yaml"

# Metadata sanity for the composite GitHub Action at the repository root
# (expressir#1040): a valid composite action, the expected inputs/outputs,
# and a check step that drives the SARIF-capable CLI surface.
RSpec.describe "action.yml" do # rubocop:disable RSpec/DescribeClass
  let(:path) { File.expand_path("../../action.yml", __dir__) }
  let(:action) { YAML.load_file(path) }

  it "is a valid composite action with a name and description" do
    aggregate_failures do
      expect(action).to be_a(Hash)
      expect(action["name"]).to be_a(String).and(satisfy { |s| !s.strip.empty? })
      expect(action["description"]).to be_a(String).and(satisfy { |s| !s.strip.empty? })
      expect(action.dig("runs", "using")).to eq("composite")
    end
  end

  it "declares the documented inputs with defaults" do
    inputs = action["inputs"]
    aggregate_failures do
      expect(inputs.keys).to include(
        "paths", "dialect", "format", "output", "version", "fail-on-error"
      )
      expect(inputs.dig("paths", "default")).to eq(".")
      expect(inputs.dig("format", "default")).to eq("sarif")
      expect(inputs.dig("output", "default")).to eq("expressir.sarif")
      expect(inputs.dig("version", "default")).to eq("latest")
      expect(inputs.dig("fail-on-error", "default")).to eq("true")
    end
  end

  it "declares the sarif and report outputs from the check step" do
    outputs = action["outputs"]
    aggregate_failures do
      expect(outputs.keys).to include("sarif", "report")
      expect(outputs.dig("sarif", "value"))
        .to eq("${{ steps.check.outputs.sarif }}")
      expect(outputs.dig("report", "value"))
        .to eq("${{ steps.check.outputs.report }}")
    end
  end

  it "runs bash steps only" do
    steps = action.dig("runs", "steps")
    aggregate_failures do
      expect(steps).to be_an(Array).and(be_truthy)
      expect(steps).not_to be_empty
      steps.each do |step|
        expect(step).to have_key("run")
        expect(step["shell"]).to eq("bash")
      end
    end
  end

  it "installs expressir, pinned or latest" do
    script = action.dig("runs", "steps", 0, "run")
    aggregate_failures do
      expect(script).to include("gem install expressir --no-document")
      expect(script).to include("--version")
      expect(script).to include("EXPRESSIR_VERSION")
    end
  end

  it "drives validate check with format, output and dialect wiring" do
    step = action.dig("runs", "steps", 1)
    script = step["run"]
    env = step["env"]
    aggregate_failures do
      expect(step["id"]).to eq("check")
      expect(script).to include(
        "expressir validate check --format",
      )
      expect(script).to include("--output")
      expect(script).to include("--dialect")
      expect(script).to include("GITHUB_OUTPUT")
      expect(script).to include("GITHUB_STEP_SUMMARY")
      expect(script).to include("INPUT_FAIL_ON_ERROR")
      expect(env.keys).to include(
        "INPUT_PATHS", "INPUT_DIALECT", "INPUT_FORMAT",
        "INPUT_OUTPUT", "INPUT_FAIL_ON_ERROR"
      )
    end
  end

  it "guards the ruby toolchain and rejects unknown formats" do
    install_script = action.dig("runs", "steps", 0, "run")
    check_script = action.dig("runs", "steps", 1, "run")
    aggregate_failures do
      expect(install_script).to include("ruby/setup-ruby")
      expect(check_script).to include("set -euo pipefail")
      expect(check_script).to include("Unsupported format")
      expect(check_script).to include("No EXPRESS files matched")
    end
  end
end
