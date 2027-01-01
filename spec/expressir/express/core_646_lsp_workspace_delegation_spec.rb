# frozen_string_literal: true

require "spec_helper"
require "json"
require "open3"

RSpec.describe Expressir::Express::Core, "#646 lsp workspace delegation" do
  # The delegation choice is made at load time (the ext registers the
  # Core singletons), so the two lanes run in separate processes: the
  # native lane as-is, the fallback lane under EXPRESSIR_DISABLE_NATIVE.
  # The script counts the bridge calls so the native lane must really
  # delegate (a dead gate shows zero calls and fails the example).
  let(:fixtures) do
    dir = Expressir.root_path.join("spec/fixtures/class_coverage")
    {
      "file:///a.exp" => File.read(dir.join("support_schema.exp")),
      "file:///b.exp" => File.read(dir.join("interfaced_items.exp")),
    }
  end

  def lane_rows(disable_native:)
    script = <<~RUBY
      require "json"
      require "expressir"
      require "expressir/lsp"

      COUNTS = Hash.new(0)
      Expressir::Express::Core.singleton_class.prepend(Module.new do
        def lsp_symbols(source)
          COUNTS[:lsp_symbols] += 1
          super
        end

        def lsp_rename_edits(source, path)
          COUNTS[:lsp_rename_edits] += 1
          super
        end
      end)

      fixtures = JSON.parse(ARGV[0])
      workspace = Expressir::Lsp::Workspace.new
      fixtures.each do |uri, text|
        workspace.open(uri: uri, text: text)
      end

      rows = {}
      fixtures.keys.each do |uri|
        rows["symbols:\#{uri}"] = workspace.symbols(uri)
        symbol = workspace.symbols(uri).find do |s|
          s["kind"] == 5 # an entity (Class)
        end
        next unless symbol

        position = symbol["selectionRange"]["start"]
        rows["rename:\#{uri}"] = workspace.rename(uri, position, "renamed_thing")
      end
      puts JSON.generate(
        "rows" => rows,
        "counts" => COUNTS,
        "native_available" => Expressir::Express::Core::NATIVE_AVAILABLE,
        "lsp_symbols_bound" => Expressir::Express::Core.bind?(:lsp_symbols),
        "lsp_rename_bound" => Expressir::Express::Core.bind?(:lsp_rename_edits),
        "symbols_lane" => workspace.documents.keys.to_h do |uri|
          [uri, workspace.document(uri).native_symbols_available?]
        end,
      )
    RUBY
    env = if disable_native
            { "EXPRESSIR_DISABLE_NATIVE" => "1" }
          else
            { "EXPRESSIR_DISABLE_NATIVE" => nil }
          end
    out, err, status = Open3.capture3(env, RbConfig.ruby, "-e", script,
                                      JSON.generate(fixtures))
    raise "lane failed: #{err}" unless status.success?

    JSON.parse(out)
  end

  it "produces identical symbol and rename rows on both lanes" do
    native = lane_rows(disable_native: false)
    fallback = lane_rows(disable_native: true)

    expect(native["rows"]).to eq(fallback["rows"])
    expect(native["rows"].keys).to include(a_string_starting_with("symbols:"))
    expect(native["rows"].keys).to include(a_string_starting_with("rename:"))
  end

  it "delegates symbols and rename to the native engine when bound" do
    native = lane_rows(disable_native: false)
    skip "native extension does not bind the LSP engines" unless
      native["lsp_symbols_bound"] && native["lsp_rename_bound"]

    expect(native["native_available"]).to be(true)
    expect(native["symbols_lane"].values).to all(be(true))
    # Two documents, each symbols call is cached after the first:
    # one native symbols parse per document.
    expect(native["counts"]["lsp_symbols"]).to eq(native["symbols_lane"].size)
    expect(native["counts"]["lsp_rename_edits"])
      .to eq(native["symbols_lane"].size)
  end

  it "keeps the fallback lane functional without the extension" do
    fallback = lane_rows(disable_native: true)
    expect(fallback["native_available"]).to be(false)
    expect(fallback["counts"].values.sum).to eq(0)
    expect(fallback["symbols_lane"].values).to all(be(false))
    symbols = fallback["rows"].values.find do |rows|
      rows.is_a?(Array) && rows.any?
    end
    expect(symbols).to be_truthy
  end
end
