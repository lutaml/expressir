# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "json"
require "open3"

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

    it "returns the same rows on repeated calls and refreshes after an edit" do
      first = document.symbols
      expect(document.symbols).to eq(first)

      document.update(source.sub("ENTITY point;",
                                 "ENTITY spot;\n  z : INTEGER;\n"))
      names = document.symbols.map { |symbol| symbol["name"] }
      expect(names).to include("spot", "z")
      expect(names).not_to include("point")
    end
  end

  describe "native symbol delegation" do
    it "selects the native lane exactly when the symbols bind is available" do
      core = Expressir::Express::Core
      expect(document.native_symbols_available?)
        .to eq(core.bind?(:lsp_symbols))
    end

    it "returns the native rows when the symbols bind is available" do
      assert_native = document.native_symbols_available?
      skip "native symbols engine unavailable" unless assert_native

      expect(document.symbols).to eq(document.native_symbols)
    end
  end

  describe "declaration and reference offset lookups" do
    it "resolves declarations and references by captured byte offset" do
      declaration = document.declaration_nodes.find do |node|
        node.id == "point"
      end
      offset = source.b.index("point")
      expect(document.declaration_at(offset, "point")).to be(declaration)
      expect(document.declaration_at(offset, "spot")).to be_nil

      ref_source = <<~EXPRESS
        SCHEMA demo;
        ENTITY point;
          x : REAL;
        END_ENTITY;
        ENTITY line;
          a : point;
        END_ENTITY;
        END_SCHEMA;
      EXPRESS
      ref_document = described_class.new(uri: "file:///ref.exp",
                                         text: ref_source)
      reference = ref_document.reference_nodes.find do |node|
        node.id == "point" && node.source_offset
      end
      expect(ref_document.reference_at(reference.source_offset))
        .to be(reference)
      expect(ref_document.reference_at(reference.source_offset + 1)).to be_nil
    end

    it "rebuilds the lookup maps after an edit" do
      offset = source.b.index("point")
      expect(document.declaration_at(offset, "point")).not_to be_nil

      edited = source.sub("ENTITY point;", "ENTITY spot;")
      document.update(edited)
      expect(document.declaration_at(offset, "point")).to be_nil
      spot = edited.b.index("spot")
      expect(document.declaration_at(spot, "spot")).not_to be_nil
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

  describe "incremental edit parity" do
    def formatted(document)
      Expressir::Express::PrettyFormatter.new(indent: 4, provenance: false)
        .format(document.file)
    end

    def with_inserted_attribute(text)
      text.sub("END_SCHEMA;",
               "ENTITY added_entity;\n  z : INTEGER;\nEND_ENTITY;\nEND_SCHEMA;")
    end

    def expect_incremental_parity(path)
      source = File.read(path, encoding: "UTF-8")
      uri = "file://#{path}"
      document = described_class.new(uri: uri, text: source, path: path)
      expect(document.parse_error).to be_nil

      edited = with_inserted_attribute(source)
      document.update(edited)
      expect(document.parse_error).to be_nil

      # The second edit on the same document takes the session's
      # edit-aware incremental path when the extension binds it.
      edited = edited.sub("z : INTEGER;", "z : REAL;")
      document.update(edited)
      expect(document.parse_error).to be_nil

      fresh = described_class.new(uri: uri, text: edited, path: path)
      expect(fresh.parse_error).to be_nil
      aggregate_failures "parity for #{path}" do
        expect(document.file.to_hash).to eq(fresh.file.to_hash)
        expect(formatted(document)).to eq(formatted(fresh))
      end
    end

    it "matches a fresh parse after an edit on the syntax fixtures" do
      %w[spec/syntax/multiple.exp
         spec/syntax/remark.exp
         spec/syntax/derived_attribute.exp
         spec/syntax/geometry_schema.exp].each do |relative|
        expect_incremental_parity(Expressir.root_path.join(relative).to_s)
      end
    end

    it "matches a fresh parse after successive single-span and multi-change edits" do
      path = Expressir.root_path.join("spec/syntax/multiple.exp").to_s
      source = File.read(path, encoding: "UTF-8")
      uri = "file://#{path}"
      document = described_class.new(uri: uri, text: source, path: path)

      edited = with_inserted_attribute(source)
      document.update(edited)
      expect(document.parse_error).to be_nil

      multi = edited
        .sub("added_entity", "renamed_added_entity")
        .sub("z : INTEGER;", "z : REAL;")
      document.update(multi)
      expect(document.parse_error).to be_nil

      fresh = described_class.new(uri: uri, text: multi, path: path)
      expect(document.file.to_hash).to eq(fresh.file.to_hash)
      expect(formatted(document)).to eq(formatted(fresh))
    end

    it "falls back to a fresh parse when the update swaps the whole document" do
      document = described_class.new(uri: "file:///demo.exp", text: source)
      replacement = "(* full replace *)\nSCHEMA swapped;\nENTITY box;\n  w : REAL;\nEND_ENTITY;\nEND_SCHEMA;"
      document.update(replacement)
      expect(document.parse_error).to be_nil

      fresh = described_class.new(uri: "file:///demo.exp", text: replacement)
      expect(document.file.to_hash).to eq(fresh.file.to_hash)
      expect(formatted(document)).to eq(formatted(fresh))
    end

    it "recovers through the incremental lane after a syntax error" do
      document = described_class.new(uri: "file:///demo.exp", text: source)
      edited = with_inserted_attribute(source)
      document.update(edited)
      expect(document.parse_error).to be_nil

      broken = edited.sub("z : INTEGER;", "z : ;")
      document.update(broken)
      expect(document.parse_error).not_to be_nil
      expect(document.schemas.map(&:id)).to eq(["demo"])

      fixed = broken.sub("z : ;", "z : BOOLEAN;")
      document.update(fixed)
      expect(document.parse_error).to be_nil
      fresh = described_class.new(uri: "file:///demo.exp", text: fixed)
      expect(document.file.to_hash).to eq(fresh.file.to_hash)
      expect(formatted(document)).to eq(formatted(fresh))
    end

    it "keeps the schema-not-found error on a remark-only update" do
      skip "native direct-model lane unavailable" unless Expressir::Express::Core.bind?(:parse_to_model_attached)

      document = described_class.new(uri: "file:///demo.exp", text: source)
      document.update("-- only a remark\n")
      expect(document.parse_error).to be_a(Expressir::SchemaNotFoundError)
      expect(document.schemas.map(&:id)).to eq(["demo"])
    end

    it "matches a fresh parse on a small SRL subset" do
      stepmod = ENV["STEPMOD_DIR"] ||
        File.expand_path("~/src/mn/iso-10303-stepmod")
      corpus = File.join(stepmod, "data/resources")
      skip "stepmod corpus not present at #{corpus}" unless Dir.exist?(corpus)

      files = %w[
        expression_extensions_schema/expression_extensions_schema.exp
        certification_schema/certification_schema.exp
        structural_response_definition_schema/structural_response_definition_schema.exp
        geometric_model_schema/geometric_model_schema_annotated.exp
      ].map { |relative| File.join(corpus, relative) }
        .select { |path| File.file?(path) }
      expect(files).not_to be_empty
      files.each { |path| expect_incremental_parity(path) }
    end
  end

  describe "native and Ruby fallback lanes" do
    it "produce the same edit-vs-fresh parity on both lanes" do
      script = <<~RUBY
        require "json"
        require "expressir"
        require "expressir/lsp"

        source, edited = ARGV
        uri = "file:///demo.exp"
        document = Expressir::Lsp::Document.new(uri: uri, text: source)
        document.update(edited)
        fresh = Expressir::Lsp::Document.new(uri: uri, text: edited)
        format = lambda do |doc|
          Expressir::Express::PrettyFormatter.new(indent: 4, provenance: false)
            .format(doc.file)
        end
        puts JSON.generate(
          updated_hash: document.file.to_hash,
          fresh_hash: fresh.file.to_hash,
          updated_format: format.call(document),
          fresh_format: format.call(fresh),
          error: document.parse_error&.class&.name,
          native: Expressir::Express::Core::NATIVE_AVAILABLE,
        )
      RUBY
      source = "SCHEMA demo;\nENTITY point;\n  x : REAL;\nEND_ENTITY;\nEND_SCHEMA;\n"
      edited = source.sub("x : REAL;", "x : INTEGER;")
      results = [nil, "1"].map do |disable|
        env = disable ? { "EXPRESSIR_DISABLE_NATIVE" => "1" } : {}
        out, err, status = Open3.capture3(env, RbConfig.ruby, "-e", script,
                                          source, edited)
        raise "lane failed: #{err}" unless status.success?

        JSON.parse(out)
      end
      expect(results[0]["native"])
        .to eq(Expressir::Express::Core::NATIVE_AVAILABLE)
      expect(results[1]["native"]).to be(false)
      results.each do |result|
        expect(result["error"]).to be_nil
        expect(result["updated_hash"]).to eq(result["fresh_hash"])
        expect(result["updated_format"]).to eq(result["fresh_format"])
      end
    end
  end
end
