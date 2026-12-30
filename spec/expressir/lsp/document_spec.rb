# frozen_string_literal: true

require "spec_helper"
require "expressir"

RSpec.describe Expressir::Lsp::Document do
  subject(:document) do
    described_class.new(uri: "file:///demo.exp", text: source)
  end

  let(:source) do
    <<~EXPRESS
      SCHEMA demo;
      ENTITY point;
        x : REAL;
        y : REAL;

      END_ENTITY;
      END_SCHEMA;
    EXPRESS
  end

  describe "#position and #byte_offset" do
    it "round-trips byte offsets through UTF-16 positions" do
      offset = source.index("point")
      position = document.position(offset)
      expect(position).to eq("line" => 1, "character" => 7)
      expect(document.byte_offset(1, 7)).to eq(offset)
    end

    it "counts astral characters as two UTF-16 units" do
      text = "SCHEMA demo;\n-- \u{1F600}\nENTITY point;\nEND_ENTITY;\nEND_SCHEMA;\n"
      document = described_class.new(uri: "file:///emoji.exp", text: text)
      position = document.position(text.b.index("ENTITY"))
      expect(position).to eq("line" => 2, "character" => 0)
    end
  end

  describe "#token_at" do
    it "returns the identifier under the cursor" do
      position = document.position(source.index("point"))
      token = document.token_at(position)
      expect(token.text).to eq("point")
      expect(token.start_byte).to eq(source.index("point"))
    end

    it "returns nil on a blank line and reads adjacent tokens" do
      expect(document.token_at("line" => 4, "character" => 0)).to be_nil
      expect(document.token_at("line" => 0, "character" => 7).text).to eq("demo")
    end
  end

  describe "#symbols" do
    it "lists declarations with kind and name ranges" do
      symbols = document.symbols
      expect(symbols.map { |symbol| symbol["name"] })
        .to include("demo", "point", "x", "y")
      point = symbols.find { |symbol| symbol["name"] == "point" }
      expect(point["kind"]).to eq(5)
      expect(point["selectionRange"]["start"]).to eq("line" => 1,
                                                     "character" => 7)
    end
  end

  describe "parse failures" do
    it "records the error and keeps the last good tree" do
      document.update("SCHEMA demo;\nENTITY point\nEND_SCHEMA;\n")
      expect(document.parse_error).not_to be_nil
      expect(document.schemas.map(&:id)).to eq(["demo"])
    end
  end

  describe "#apply_content_changes" do
    it "splices a single ranged change" do
      text = document.apply_content_changes([
                                              { "range" => { "start" => { "line" => 1, "character" => 7 },
                                                             "end" => { "line" => 1, "character" => 12 } },
                                                "text" => "spot" },
                                            ])
      expect(text).to eq(source.sub("point", "spot"))
    end

    it "applies multiple changes sequentially against the evolving text" do
      changes = [
        { "range" => { "start" => { "line" => 3, "character" => 0 },
                       "end" => { "line" => 3, "character" => 0 } },
          "text" => "  z : INTEGER;\n" },
        { "range" => { "start" => { "line" => 4, "character" => 6 },
                       "end" => { "line" => 4, "character" => 10 } },
          "text" => "INTEGER" },
      ]
      expect(document.apply_content_changes(changes)).to eq(<<~EXPRESS)
        SCHEMA demo;
        ENTITY point;
          x : REAL;
          z : INTEGER;
          y : INTEGER;

        END_ENTITY;
        END_SCHEMA;
      EXPRESS
    end

    it "measures ranged offsets in UTF-16 code units" do
      text = "SCHEMA demo;\n(* \u{1F600} *) ENTITY point;\nEND_ENTITY;\nEND_SCHEMA;\n"
      emoji_document = described_class.new(uri: "file:///emoji.exp",
                                           text: text)
      edited = emoji_document.apply_content_changes([
                                                      { "range" => { "start" => { "line" => 1, "character" => 16 },
                                                                     "end" => { "line" => 1, "character" => 21 } },
                                                        "text" => "spot" },
                                                    ])
      expect(edited).to eq(text.sub("point", "spot"))
    end

    it "clamps ranges on the last line and past the line end" do
      tail = described_class.new(uri: "file:///tail.exp",
                                 text: "SCHEMA tail;\nEND_SCHEMA;")
      edited = tail.apply_content_changes([
                                            { "range" => { "start" => { "line" => 1, "character" => 11 },
                                                           "end" => { "line" => 1, "character" => 20 } },
                                              "text" => " -- done" },
                                          ])
      expect(edited).to eq("SCHEMA tail;\nEND_SCHEMA; -- done")
    end

    it "replaces the whole text when a change carries no range" do
      replacement = "SCHEMA demo;\nEND_SCHEMA;\n"
      expect(document.apply_content_changes([{ "text" => replacement }]))
        .to eq(replacement)
    end
  end

  describe "native direct-model lane" do
    it "resolves references and transfers the file header remark" do
      text = <<~EXPRESS
        -- header note
        SCHEMA demo;
        ENTITY point;
          x : REAL;
        END_ENTITY;
        ENTITY line;
          a : point;
        END_ENTITY;
        END_SCHEMA;
      EXPRESS
      document = described_class.new(uri: "file:///demo.exp", text: text)
      expect(document.parse_error).to be_nil
      schema = document.schemas.first
      expect(schema.header.to_s).to include("header note")
      attribute = schema.entities.find { |entity| entity.id == "line" }
        .attributes.first
      expect(attribute.type.base_path.to_s).to include("point")
    end
  end

  describe "incremental updates" do
    it "replaces the tree on a successful edit and recovers after a syntax error" do
      document.update("SCHEMA demo;\nENTITY point;\n  x : INTEGER;\nEND_ENTITY;\nEND_SCHEMA;\n")
      expect(document.parse_error).to be_nil
      expect(document.symbols.map { |symbol| symbol["name"] })
        .to include("point", "x")

      document.update("SCHEMA demo;\nENTITY point\nEND_SCHEMA;\n")
      expect(document.parse_error).not_to be_nil
      expect(document.schemas.map(&:id)).to eq(["demo"])

      document.update(source)
      expect(document.parse_error).to be_nil
      expect(document.symbols.map { |symbol| symbol["name"] })
        .to include("demo", "point", "x", "y")
    end

    it "keeps the edit span on character boundaries through multibyte text" do
      text = "SCHEMA demo;\n-- \u{1F600}\nENTITY point;\nEND_ENTITY;\nEND_SCHEMA;\n"
      document = described_class.new(uri: "file:///emoji.exp", text: text)
      document.update(text.sub("\u{1F600}", "\u{1F601}"))
      expect(document.parse_error).to be_nil
      expect(document.symbols.map { |symbol| symbol["name"] })
        .to include("demo", "point")
    end
  end
end
