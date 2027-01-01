# frozen_string_literal: true

require "spec_helper"
require "json"
require "rbconfig"

RSpec.describe Expressir::Interop::Expressg::Renderer do
  let(:document) do
    Expressir::Interop::Expressg::Dim.document(
      graph_id: "demo",
      title: "Demo diagram",
      description: "EXPRESS-G demo diagram",
      children: [
        Expressir::Interop::Expressg::Dim.node(
          id: "entity-a",
          content: [Expressir::Interop::Expressg::Dim.label("a", "title")],
        ),
        Expressir::Interop::Expressg::Dim.node(
          id: "entity-b",
          content: [Expressir::Interop::Expressg::Dim.label("b", "title")],
        ),
      ],
      edges: [
        Expressir::Interop::Expressg::Dim.edge(
          id: "subtype-b",
          sources: ["entity-b"],
          targets: ["entity-a"],
          style: "generalization",
          line: "thick",
          ends: { "target" => "open-circle" },
        ),
      ],
    )
  end

  def deep_copy(document)
    JSON.parse(JSON.generate(document))
  end

  describe "document validation" do
    it "rejects input that is neither a Hash nor a JSON String" do
      expect { described_class.render(42) }
        .to raise_error(described_class::InvalidDocumentError,
                        /must be a Hash or a JSON String/)
    end

    it "rejects malformed JSON" do
      expect { described_class.render("{") }
        .to raise_error(described_class::InvalidDocumentError,
                        /not valid JSON/)
    end

    it "rejects DIM 0.1 documents and tells the caller what to emit" do
      legacy = deep_copy(document).merge("dim" => "0.1")
      expect { described_class.render(legacy) }
        .to raise_error(described_class::InvalidDocumentError,
                        /renders DIM 0\.2 documents only.*"0\.1".*Expressir::Interop::Expressg/m)
    end

    it "rejects a JSON document that is not an object" do
      expect { described_class.render("[]") }
        .to raise_error(described_class::InvalidDocumentError,
                        /must be a JSON object/)
    end

    it "validates both Hash and JSON String input before rendering" do
      renderer = described_class.new(
        env: { "EXPRESSIR_ETASSIA_BIN" => "/nonexistent/etassia" },
      )
      expect { renderer.render(document) }
        .to raise_error(described_class::UnavailableError,
                        %r{/nonexistent/etassia})
      expect { renderer.render(JSON.generate(document)) }
        .to raise_error(described_class::UnavailableError,
                        %r{/nonexistent/etassia})
    end
  end

  describe "engine resolution" do
    it "reports a missing explicit etassia executable" do
      renderer = described_class.new(
        env: { "EXPRESSIR_ETASSIA_BIN" => "/nonexistent/etassia" },
      )
      expect { renderer.render(document) }
        .to raise_error(described_class::UnavailableError,
                        %r{etassia executable not found at /nonexistent/etassia})
    end

    it "reports a failing etassia executable as a render error" do
      executable = "/usr/bin/false"
      skip "#{executable} is not available" unless File.executable?(executable)

      renderer = described_class.new(
        env: { "EXPRESSIR_ETASSIA_BIN" => executable },
      )
      expect { renderer.render(document) }
        .to raise_error(described_class::RenderError,
                        /etassia render failed \(exit 1\)/)
    end
  end

  describe "etassia rendering (gated on a DIM 0.2 engine)" do
    def render_or_skip(document)
      described_class.render(document)
    rescue described_class::UnavailableError,
           described_class::UnsupportedError => e
      skip "etassia DIM 0.2 renderer not available: #{e.message}"
    end

    it "renders a DIM 0.2 document to SVG byte-identically on repeat" do
      svg = render_or_skip(document)
      expect(svg).to start_with("<svg")
      expect(svg).to include("Demo diagram")
      expect(svg).not_to include("<marker")
      expect(described_class.render(document)).to eq(svg)
      expect(render_or_skip(JSON.generate(document))).to eq(svg)
    end
  end
end
