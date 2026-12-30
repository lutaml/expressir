# frozen_string_literal: true

require "spec_helper"
require "expressir"
require "json"
require "stringio"
require "tmpdir"

ALPHA = <<~EXPRESS
  SCHEMA alpha;
  ENTITY point;
    x : REAL;
    y : REAL;
  END_ENTITY;
  TYPE colour = ENUMERATION OF (red, green);
  END_TYPE;
  END_SCHEMA;
EXPRESS

BETA = <<~EXPRESS
  SCHEMA beta;
  USE FROM alpha (point, colour AS hue);
  ENTITY shape;
    origin : point;
    tint : hue;
  END_ENTITY;
  END_SCHEMA;
EXPRESS

RSpec.describe Expressir::Lsp::Server do
  def frame(message)
    json = JSON.generate(message)
    "Content-Length: #{json.bytesize}\r\n\r\n#{json}"
  end

  def run_session(messages)
    input = StringIO.new(messages.map { |message| frame(message) }.join)
    output = StringIO.new
    status = described_class.new(input: input, output: output).run
    [status, responses(output)]
  end

  def responses(output)
    output.rewind
    messages = []
    while (header = output.gets)
      next unless header.start_with?("Content-Length:")

      output.gets
      length = header.split(":", 2).last.to_i
      messages << JSON.parse(output.read(length))
    end
    messages
  end

  def open(uri, text)
    { "jsonrpc" => "2.0", "method" => "textDocument/didOpen",
      "params" => { "textDocument" => { "uri" => uri, "languageId" => "express",
                                        "version" => 1, "text" => text } } }
  end

  def request(id, method, params)
    { "jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params }
  end

  def did_change(uri, changes)
    { "jsonrpc" => "2.0", "method" => "textDocument/didChange",
      "params" => { "textDocument" => { "uri" => uri, "version" => 2 },
                    "contentChanges" => changes } }
  end

  def ranged_change(start_line, start_character, end_line, end_character, text)
    { "range" => { "start" => { "line" => start_line,
                                "character" => start_character },
                   "end" => { "line" => end_line,
                              "character" => end_character } },
      "text" => text }
  end

  def text_range(start_line, start_character, end_line, end_character)
    { "start" => { "line" => start_line, "character" => start_character },
      "end" => { "line" => end_line, "character" => end_character } }
  end

  def open_doc(uri, text)
    { "jsonrpc" => "2.0", "method" => "textDocument/didOpen",
      "params" => { "textDocument" => { "uri" => uri, "languageId" => "express",
                                        "version" => 1, "text" => text } } }
  end

  def symbol_names(messages, id)
    messages.find { |message| message["id"] == id }["result"]
      .map { |symbol| symbol["name"] }
  end

  def format_document(id, uri, options = {})
    request(id, "textDocument/formatting",
            { "textDocument" => { "uri" => uri }, "options" => options })
  end

  def cursor_after(text, token, offset: 0, occurrence: 0)
    position = position_of(text, token, occurrence: occurrence)
    { "line" => position["line"],
      "character" => position["character"] + token.length + offset }
  end

  def decode_semantic_tokens(data, types)
    line = 0
    character = 0
    data.each_slice(5).with_object([]) do |slice, tokens|
      delta_line, delta_character, length, type_index, modifiers = slice
      line += delta_line
      character = delta_line.zero? ? character + delta_character : delta_character
      tokens << { "line" => line, "character" => character, "length" => length,
                  "type" => types[type_index], "modifiers" => modifiers }
    end
  end

  def position_of(text, token, occurrence: 0)
    index = -1
    (occurrence + 1).times { index = text.index(token, index + 1) }
    line = text[0...index].count("\n")
    line_start = text[0...index].rindex("\n")
    line_start = line_start ? line_start + 1 : 0
    { "line" => line, "character" => index - line_start }
  end

  def apply_changes(text, edits)
    edits.sort_by { |edit| -edit["range"]["start"]["line"] }.reduce(text) do |result, edit|
      start_position = edit["range"]["start"]
      end_position = edit["range"]["end"]
      start_byte = offset_at(result, start_position)
      end_byte = offset_at(result, end_position)
      result[0...start_byte] + edit["newText"] + result[end_byte..]
    end
  end

  def offset_at(text, position)
    line_start = 0
    position["line"].times { line_start = text.index("\n", line_start) + 1 }
    line_start + position["character"]
  end

  it "advertises LSP 3.17 capabilities and exits cleanly" do
    status, messages = run_session([
                                     request(1, "initialize", {}),
                                     request(2, "shutdown", {}),
                                     { "jsonrpc" => "2.0", "method" => "exit" },
                                   ])
    expect(status).to eq(0)
    initialize_result = messages.find { |message| message["id"] == 1 }["result"]
    expect(initialize_result["capabilities"]).to include(
      "positionEncoding" => "utf-16",
      "definitionProvider" => true,
      "referencesProvider" => true,
      "hoverProvider" => true,
      "documentSymbolProvider" => true,
      "documentFormattingProvider" => true,
      "completionProvider" => { "triggerCharacters" => [".", "\\"],
                                "resolveProvider" => false },
      "semanticTokensProvider" => include(
        "legend" => include(
          "tokenTypes" => include("keyword", "type", "class", "function",
                                  "variable", "enumMember", "comment", "string"),
        ),
        "full" => true,
      ),
      "documentHighlightProvider" => true,
      "foldingRangeProvider" => true,
      "workspaceSymbolProvider" => true,
      "textDocumentSync" => include("change" => 2),
      "declarationProvider" => true,
      "typeDefinitionProvider" => true,
      "implementationProvider" => true,
      "documentRangeFormattingProvider" => true,
      "documentOnTypeFormattingProvider" => include("firstTriggerCharacter" => ";"),
      "signatureHelpProvider" => include("triggerCharacters" => include("(", ",")),
      "codeActionProvider" => include("codeActionKinds" => ["quickfix"],
                                      "resolveProvider" => true),
      "codeLensProvider" => { "resolveProvider" => true },
      "inlayHintProvider" => { "resolveProvider" => false },
      "documentLinkProvider" => { "resolveProvider" => false },
      "selectionRangeProvider" => true,
      "callHierarchyProvider" => true,
      "diagnosticProvider" => include("workspaceDiagnostics" => true),
      "workspace" => include("fileOperations" => include("willRename")),
    )
    expect(initialize_result["serverInfo"]["name"]).to eq("expressir-lsp")
  end

  describe "incremental text sync" do
    it "advertises incremental change sync" do
      _status, messages = run_session([
                                        request(1, "initialize", {}),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      sync = messages.find { |message| message["id"] == 1 }
        .dig("result", "capabilities", "textDocumentSync")
      expect(sync["change"]).to eq(2)
    end

    it "applies a single ranged change" do
      _status, messages = run_session([
                                        open("file:///alpha.exp", ALPHA),
                                        did_change("file:///alpha.exp", [
                                                     ranged_change(1, 7, 1, 12,
                                                                   "location"),
                                                   ]),
                                        request(2, "textDocument/documentSymbol",
                                                { "textDocument" => { "uri" => "file:///alpha.exp" } }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      names = symbol_names(messages, 2)
      expect(names).to include("location")
      expect(names).not_to include("point")
    end

    it "applies multiple changes in one notification sequentially" do
      changes = [
        ranged_change(2, 0, 2, 0, "  z : INTEGER;\n"),
        ranged_change(4, 2, 4, 3, "w"),
      ]
      _status, messages = run_session([
                                        open("file:///alpha.exp", ALPHA),
                                        did_change("file:///alpha.exp", changes),
                                        request(2, "textDocument/documentSymbol",
                                                { "textDocument" => { "uri" => "file:///alpha.exp" } }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      names = symbol_names(messages, 2)
      expect(names).to include("x", "z", "w")
      expect(names).not_to include("y")
      diagnostics = messages.select do |message|
        message["method"] == "textDocument/publishDiagnostics"
      end
      expect(diagnostics.last["params"]["diagnostics"]).to eq([])
    end

    it "applies ranged changes with UTF-16 offsets after astral characters" do
      text = "SCHEMA emo;\n(* \u{1F600} *) ENTITY point;\nEND_ENTITY;\nEND_SCHEMA;\n"
      _status, messages = run_session([
                                        open("file:///emoji.exp", text),
                                        did_change("file:///emoji.exp", [
                                                     ranged_change(1, 16, 1, 21,
                                                                   "spot"),
                                                   ]),
                                        request(2, "textDocument/documentSymbol",
                                                { "textDocument" => { "uri" => "file:///emoji.exp" } }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      names = symbol_names(messages, 2)
      expect(names).to include("spot")
      expect(names).not_to include("point")
    end

    it "edits a range on the last line without a trailing newline" do
      text = "SCHEMA tail;\nEND_SCHEMA;"
      _status, messages = run_session([
                                        open("file:///tail.exp", text),
                                        did_change("file:///tail.exp", [
                                                     ranged_change(1, 11, 1, 20,
                                                                   " -- done"),
                                                   ]),
                                        request(2, "textDocument/documentSymbol",
                                                { "textDocument" => { "uri" => "file:///tail.exp" } }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      expect(symbol_names(messages, 2)).to include("tail")
      diagnostics = messages.select do |message|
        message["method"] == "textDocument/publishDiagnostics"
      end
      expect(diagnostics.last["params"]["diagnostics"]).to eq([])
    end

    it "still accepts full-document changes" do
      replacement = "SCHEMA gamma;\nENTITY shape;\n  w : REAL;\nEND_ENTITY;\nEND_SCHEMA;\n"
      _status, messages = run_session([
                                        open("file:///alpha.exp", ALPHA),
                                        did_change("file:///alpha.exp", [
                                                     { "text" => replacement },
                                                   ]),
                                        request(2, "textDocument/documentSymbol",
                                                { "textDocument" => { "uri" => "file:///alpha.exp" } }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      names = symbol_names(messages, 2)
      expect(names).to include("gamma", "shape", "w")
      expect(names).not_to include("point")
    end
  end

  it "publishes diagnostics on open and clears resolvable cross-document notes" do
    _status, messages = run_session([
                                      open("file:///alpha.exp", ALPHA),
                                      open("file:///beta.exp", BETA),
                                      { "jsonrpc" => "2.0", "method" => "exit" },
                                    ])
    diagnostics = messages.select do |message|
      message["method"] == "textDocument/publishDiagnostics"
    end
    expect(diagnostics.map { |message| message["params"]["diagnostics"] })
      .to eq([[], []])
  end

  it "reports parse errors with a range" do
    broken = "SCHEMA broken;\nENTITY thing\nEND_SCHEMA;\n"
    _status, messages = run_session([
                                      open("file:///broken.exp", broken),
                                      { "jsonrpc" => "2.0", "method" => "exit" },
                                    ])
    diagnostic = messages.find do |message|
      message["method"] == "textDocument/publishDiagnostics"
    end["params"]["diagnostics"].first
    expect(diagnostic["severity"]).to eq(1)
    expect(diagnostic["range"]["start"]["line"]).to be >= 0
  end

  it "returns document symbols" do
    _status, messages = run_session([
                                      open("file:///alpha.exp", ALPHA),
                                      request(2, "textDocument/documentSymbol",
                                              { "textDocument" => { "uri" => "file:///alpha.exp" } }),
                                      { "jsonrpc" => "2.0", "method" => "exit" },
                                    ])
    symbols = messages.find { |message| message["id"] == 2 }["result"]
    expect(symbols.map { |symbol| symbol["name"] })
      .to include("alpha", "point", "colour")
  end

  it "navigates a USE ladder and its alias map" do
    beta_position = position_of(BETA, "origin : point")
    beta_position["character"] += "origin : ".length
    _status, messages = run_session([
                                      open("file:///alpha.exp", ALPHA),
                                      open("file:///beta.exp", BETA),
                                      request(2, "textDocument/definition",
                                              { "textDocument" => { "uri" => "file:///beta.exp" },
                                                "position" => beta_position }),
                                      request(3, "textDocument/definition",
                                              { "textDocument" => { "uri" => "file:///beta.exp" },
                                                "position" => position_of(BETA, "tint : hue")
                                                  .merge("character" => 9) }),
                                      { "jsonrpc" => "2.0", "method" => "exit" },
                                    ])
    point_definition = messages.find { |message| message["id"] == 2 }["result"]
    expect(point_definition["uri"]).to eq("file:///alpha.exp")
    expect(point_definition["range"]["start"]["line"]).to eq(1)

    hue_definition = messages.find { |message| message["id"] == 3 }["result"]
    expect(hue_definition["uri"]).to eq("file:///alpha.exp")
    expect(hue_definition["range"]["start"]["line"]).to eq(5)
  end

  it "lists references across schemas" do
    _status, messages = run_session([
                                      open("file:///alpha.exp", ALPHA),
                                      open("file:///beta.exp", BETA),
                                      request(2, "textDocument/references",
                                              { "textDocument" => { "uri" => "file:///alpha.exp" },
                                                "position" => position_of(ALPHA, "point"),
                                                "context" => { "includeDeclaration" => true } }),
                                      { "jsonrpc" => "2.0", "method" => "exit" },
                                    ])
    references = messages.find { |message| message["id"] == 2 }["result"]
    uri_lines = references.map { |location| [location["uri"], location["range"]["start"]["line"]] }
    expect(uri_lines).to include(["file:///alpha.exp", 1],
                                 ["file:///beta.exp", 1],
                                 ["file:///beta.exp", 3])
  end

  it "hovers a declaration through the pretty formatter" do
    _status, messages = run_session([
                                      open("file:///alpha.exp", ALPHA),
                                      request(2, "textDocument/hover",
                                              { "textDocument" => { "uri" => "file:///alpha.exp" },
                                                "position" => position_of(ALPHA, "point") }),
                                      { "jsonrpc" => "2.0", "method" => "exit" },
                                    ])
    contents = messages.find { |message| message["id"] == 2 }["result"]["contents"]
    expect(contents["kind"]).to eq("markdown")
    expect(contents["value"]).to include("ENTITY point")
  end

  describe "textDocument/formatting" do
    it "formats a schema into a full-document edit" do
      _status, messages = run_session([
                                        open("file:///alpha.exp", ALPHA),
                                        format_document(2, "file:///alpha.exp"),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      edits = messages.find { |message| message["id"] == 2 }["result"]
      expect(edits.size).to eq(1)
      edit = edits.first
      expect(edit["range"]["start"]).to eq("line" => 0, "character" => 0)
      expected = Expressir::Express::PrettyFormatter
        .new(indent: 4, provenance: false)
        .format(Expressir::Express::Parser.from_exp(ALPHA, include_source: true))
      expect(edit["newText"]).to eq(expected)
      formatted = apply_changes(ALPHA, edits)
      expect(formatted).to eq(expected)
      parsed = Expressir::Express::Parser.from_exp(formatted)
      expect(parsed.schemas.first.entities.map(&:id)).to eq(["point"])
      expect { Expressir::Express::Formatter.format(parsed.schemas.first) }
        .not_to raise_error
    end

    it "is idempotent" do
      _status, messages = run_session([
                                        open("file:///alpha.exp", ALPHA),
                                        format_document(2, "file:///alpha.exp"),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      first = messages.find { |message| message["id"] == 2 }["result"]
      formatted = apply_changes(ALPHA, first)

      _status, messages = run_session([
                                        open("file:///formatted.exp", formatted),
                                        format_document(2, "file:///formatted.exp"),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      second = messages.find { |message| message["id"] == 2 }["result"]
      expect(second.first["newText"]).to eq(first.first["newText"])
    end

    it "honors tabSize and insertSpaces" do
      _status, messages = run_session([
                                        open("file:///alpha.exp", ALPHA),
                                        format_document(2, "file:///alpha.exp",
                                                        { "tabSize" => 2,
                                                          "insertSpaces" => true }),
                                        format_document(3, "file:///alpha.exp",
                                                        { "tabSize" => 4,
                                                          "insertSpaces" => false }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      two_spaces = messages.find { |message| message["id"] == 2 }
        .dig("result", 0, "newText")
      expect(two_spaces).to include("\n  x : REAL;")
      expect(two_spaces).not_to include("\n    x : REAL;")
      tabs = messages.find { |message| message["id"] == 3 }
        .dig("result", 0, "newText")
      expect(tabs).to include("\n\tx : REAL;")
    end

    it "returns nil for a document with a parse error" do
      broken = "SCHEMA broken;\nENTITY thing\nEND_SCHEMA;\n"
      _status, messages = run_session([
                                        open("file:///broken.exp", broken),
                                        format_document(2, "file:///broken.exp"),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      result = messages.find { |message| message["id"] == 2 }["result"]
      expect(result).to be_nil
    end
  end

  describe "textDocument/completion" do
    let(:geo) do
      <<~EXPRESS
        SCHEMA geo;
        ENTITY point;
          x : REAL;
          y : REAL;
        END_ENTITY;
        ENTITY base;
          b : REAL;
        END_ENTITY;
        ENTITY shape SUBTYPE OF (base);
          origin : point;
        WHERE
          WR1: origin.x > 0;
          WR2: SELF\\shape.origin.x > 0;
          WR3: SELF\\base.b > 0;
        END_ENTITY;
        FUNCTION ffn(p : REAL) : REAL;
        LOCAL
          v : REAL;
        END_LOCAL;
          v := p + ABS(p);
          RETURN (v);
        END_FUNCTION;
        END_SCHEMA;
      EXPRESS
    end

    it "offers in-scope declarations and builtins inside an expression" do
      _status, messages = run_session([
                                        open("file:///geo.exp", geo),
                                        request(2, "textDocument/completion",
                                                { "textDocument" => { "uri" => "file:///geo.exp" },
                                                  "position" => cursor_after(geo, "v := p + ") }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      items = messages.find { |message| message["id"] == 2 }["result"]
      labels = items.map { |item| item["label"] }
      expect(labels).to include("v", "p", "point", "ABS", "SIZEOF")
      expect(items.find { |item| item["label"] == "ABS" })
        .to include("kind" => 3, "detail" => "builtin function")
      expect(items.find { |item| item["label"] == "point" })
        .to include("kind" => 7, "detail" => "entity")
      variable = items.find { |item| item["label"] == "v" }
      expect(variable).to include("kind" => 6, "detail" => "variable")
      expect(variable["textEdit"]["newText"]).to eq("v")
    end

    it "offers schema-level keywords at schema top level" do
      _status, messages = run_session([
                                        open("file:///alpha.exp", ALPHA),
                                        request(2, "textDocument/completion",
                                                { "textDocument" => { "uri" => "file:///alpha.exp" },
                                                  "position" => cursor_after(ALPHA, "SCHEMA alpha;") }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      items = messages.find { |message| message["id"] == 2 }["result"]
      labels = items.map { |item| item["label"] }
      expect(labels).to include("ENTITY", "TYPE", "FUNCTION", "USE",
                                "REFERENCE")
      expect(items.find { |item| item["label"] == "ENTITY" })
        .to include("kind" => 14, "detail" => "keyword")
    end

    it "resolves a dotted qualifier to the entity's attributes" do
      _status, messages = run_session([
                                        open("file:///geo.exp", geo),
                                        request(2, "textDocument/completion",
                                                { "textDocument" => { "uri" => "file:///geo.exp" },
                                                  "position" => cursor_after(geo, "origin.") }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      labels = messages.find { |message| message["id"] == 2 }["result"]
        .map { |item| item["label"] }
      expect(labels).to include("x", "y")
      expect(labels).not_to include("b")
    end

    it "resolves SELF\\ supertype names and their attributes" do
      _status, messages = run_session([
                                        open("file:///geo.exp", geo),
                                        request(2, "textDocument/completion",
                                                { "textDocument" => { "uri" => "file:///geo.exp" },
                                                  "position" => cursor_after(geo, "SELF\\") }),
                                        request(3, "textDocument/completion",
                                                { "textDocument" => { "uri" => "file:///geo.exp" },
                                                  "position" => cursor_after(geo, "SELF\\shape.") }),
                                        request(4, "textDocument/completion",
                                                { "textDocument" => { "uri" => "file:///geo.exp" },
                                                  "position" => cursor_after(geo, "SELF\\base.") }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      supertypes = messages.find { |message| message["id"] == 2 }["result"]
        .map { |item| item["label"] }
      expect(supertypes).to include("shape", "base")
      shape_attributes = messages.find { |message| message["id"] == 3 }["result"]
        .map { |item| item["label"] }
      expect(shape_attributes).to include("origin")
      base_attributes = messages.find { |message| message["id"] == 4 }["result"]
        .map { |item| item["label"] }
      expect(base_attributes).to include("b")
    end

    it "offers interface-visible declarations across open documents" do
      _status, messages = run_session([
                                        open("file:///alpha.exp", ALPHA),
                                        open("file:///beta.exp", BETA),
                                        request(2, "textDocument/completion",
                                                { "textDocument" => { "uri" => "file:///beta.exp" },
                                                  "position" => position_of(BETA, "tint : hue")
                                                    .merge("character" => 2) }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      labels = messages.find { |message| message["id"] == 2 }["result"]
        .map { |item| item["label"] }
      expect(labels).to include("point", "hue", "origin", "tint")
    end
  end

  describe "navigation capabilities" do
    let(:semantic_schema) do
      <<~EXPRESS
        SCHEMA sem;
        -- note \u{1F600}
        (* \u{1F600} *) ENTITY point;
          x : REAL;
        WHERE
          WR1: x > 0;
        END_ENTITY;
        TYPE colour = ENUMERATION OF (red, green);
        END_TYPE;
        CONSTANT c : STRING := 'hello';
        END_CONSTANT;
        FUNCTION ffn(p : REAL) : REAL;
          RETURN (p);
        END_FUNCTION;
        END_SCHEMA;
      EXPRESS
    end

    it "encodes semantic tokens with UTF-16 positions" do
      _status, messages = run_session([
                                        open("file:///sem.exp", semantic_schema),
                                        request(2, "textDocument/semanticTokens/full",
                                                { "textDocument" => { "uri" => "file:///sem.exp" } }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      result = messages.find { |message| message["id"] == 2 }["result"]
      tokens = decode_semantic_tokens(
        result["data"],
        Expressir::Lsp::SemanticTokens::TOKEN_TYPES,
      )
      expect(tokens.map { |token| token["type"] }.uniq)
        .to include("keyword", "type", "class", "function", "variable",
                    "enumMember", "comment", "string")
      comment = tokens.find do |token|
        token["line"] == 1 && token["character"].zero?
      end
      expect(comment).to include("length" => 10, "type" => "comment")
      entity = tokens.find do |token|
        token["line"] == 2 && token["character"] == 16
      end
      expect(entity).to include("length" => 5, "type" => "class",
                                "modifiers" => 1)
      expect(tokens.find { |token| token["type"] == "string" })
        .to include("length" => 7)
      parameter = tokens.find do |token|
        token["line"] == 11 && token["character"] == 13
      end
      expect(parameter).to include("type" => "variable", "modifiers" => 1)
      reference = tokens.find do |token|
        token["line"] == 5 && token["character"] == 7
      end
      expect(reference).to include("type" => "variable", "modifiers" => 0)
    end

    it "highlights a declaration and its references within the document" do
      text = <<~EXPRESS
        SCHEMA hl;
        ENTITY point;
          x : REAL;
        END_ENTITY;
        ENTITY line;
          a : point;
          b : point;
        END_ENTITY;
        END_SCHEMA;
      EXPRESS
      _status, messages = run_session([
                                        open("file:///hl.exp", text),
                                        request(2, "textDocument/documentHighlight",
                                                { "textDocument" => { "uri" => "file:///hl.exp" },
                                                  "position" => { "line" => 1, "character" => 7 } }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      highlights = messages.find { |message| message["id"] == 2 }["result"]
      expect(highlights).to contain_exactly(
        { "range" => { "start" => { "line" => 1, "character" => 7 },
                       "end" => { "line" => 1, "character" => 12 } },
          "kind" => 3 },
        { "range" => { "start" => { "line" => 5, "character" => 6 },
                       "end" => { "line" => 5, "character" => 11 } },
          "kind" => 2 },
        { "range" => { "start" => { "line" => 6, "character" => 6 },
                       "end" => { "line" => 6, "character" => 11 } },
          "kind" => 2 },
      )
    end

    it "returns folding ranges for scopes and remark blocks" do
      text = <<~EXPRESS
        SCHEMA fold;
        -- header one
        -- header two
        ENTITY point;
          x : REAL;
        END_ENTITY;
        (* block
           comment *)
        TYPE colour = ENUMERATION OF (red, green);
        END_TYPE;
        END_SCHEMA;
      EXPRESS
      _status, messages = run_session([
                                        open("file:///fold.exp", text),
                                        request(2, "textDocument/foldingRange",
                                                { "textDocument" => { "uri" => "file:///fold.exp" } }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      ranges = messages.find { |message| message["id"] == 2 }["result"]
      expect(ranges).to include(
        { "startLine" => 0, "endLine" => 10, "kind" => "region" },
        { "startLine" => 1, "endLine" => 2, "kind" => "comment" },
        { "startLine" => 3, "endLine" => 5, "kind" => "region" },
        { "startLine" => 6, "endLine" => 7, "kind" => "comment" },
        { "startLine" => 8, "endLine" => 9, "kind" => "region" },
      )
    end

    it "lists workspace symbols across open documents with a query filter" do
      _status, messages = run_session([
                                        open("file:///alpha.exp", ALPHA),
                                        open("file:///beta.exp", BETA),
                                        request(2, "workspace/symbol", { "query" => "po" }),
                                        request(3, "workspace/symbol", { "query" => "" }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      filtered = messages.find { |message| message["id"] == 2 }["result"]
      expect(filtered.map { |symbol| symbol["name"] }).to eq(["point"])
      expect(filtered.first).to include(
        "kind" => 5,
        "location" => {
          "uri" => "file:///alpha.exp",
          "range" => { "start" => { "line" => 1, "character" => 7 },
                       "end" => { "line" => 1, "character" => 12 } },
        },
      )
      all = messages.find { |message| message["id"] == 3 }["result"]
      expect(all.map { |symbol| symbol["name"] })
        .to include("alpha", "point", "colour", "beta", "shape")
      expect(all.map { |symbol| symbol["location"]["uri"] }.uniq)
        .to contain_exactly("file:///alpha.exp", "file:///beta.exp")
    end
  end

  it "renames a declaration across two schemas and keeps both parseable" do
    _status, messages = run_session([
                                      open("file:///alpha.exp", ALPHA),
                                      open("file:///beta.exp", BETA),
                                      request(2, "textDocument/rename",
                                              { "textDocument" => { "uri" => "file:///alpha.exp" },
                                                "position" => position_of(ALPHA, "point"),
                                                "newName" => "location" }),
                                      { "jsonrpc" => "2.0", "method" => "exit" },
                                    ])
    changes = messages.find { |message| message["id"] == 2 }["result"]["changes"]
    renamed_alpha = apply_changes(ALPHA, changes.fetch("file:///alpha.exp"))
    renamed_beta = apply_changes(BETA, changes.fetch("file:///beta.exp"))

    expect(renamed_alpha).to include("ENTITY location;")
    expect(renamed_beta).to include("USE FROM alpha (location, colour AS hue);")
    expect(renamed_beta).to include("origin : location;")
    expect(renamed_beta).to include("tint : hue;")

    original = Expressir::Express::Parser.from_exp(ALPHA, include_source: true)
    revised = Expressir::Express::Parser.from_exp(renamed_alpha, include_source: true)
    deltas = Expressir::Express::SchemaCompare.compare(original.schemas.first,
                                                       revised.schemas.first)
    expect(deltas.map(&:path)).to include("alpha.point", "alpha.location")
    expect(deltas.map(&:op)).to include(:removed, :added)
    expect { Expressir::Express::Parser.from_exp(renamed_beta) }.not_to raise_error
    expect { Expressir::Express::Formatter.format(revised.schemas.first) }
      .not_to raise_error
  end

  describe "LSP 3.17 feature set" do
    let(:calls_source) do
      <<~EXPRESS
        SCHEMA calls;
        ENTITY base;
          b : REAL;
        END_ENTITY;
        ENTITY shape SUBTYPE OF (base);
          origin : point;
        WHERE
          WR1: origin.x > 0;
          bad: SELF\\shape.origin.y > 0;
        END_ENTITY;
        ENTITY point;
          x : REAL;
          y : REAL;
        END_ENTITY;
        ENTITY circle SUBTYPE OF (shape);
          r : REAL;
        END_ENTITY;
        ENTITY box SUBTYPE OF (base);
          w : REAL;
        END_ENTITY;
        FUNCTION leaf(x : REAL) : REAL;
          RETURN (x);
        END_FUNCTION;
        FUNCTION middle(p : REAL) : REAL;
          RETURN (leaf(p));
        END_FUNCTION;
        FUNCTION top(q : REAL) : REAL;
          RETURN (middle(q) + leaf(q));
        END_FUNCTION;
        PROCEDURE proc(a : REAL);
          proc(a);
        END_PROCEDURE;
        END_SCHEMA;
      EXPRESS
    end

    let(:hint_source) do
      <<~EXPRESS
        SCHEMA geo;
        ENTITY point;
          x : REAL;
          y : REAL;
        END_ENTITY;
        FUNCTION make(v : REAL; n : INTEGER) : REAL;
          RETURN (v);
        END_FUNCTION;
        FUNCTION combine() : REAL;
          RETURN (make(1.0, 2) + ABS(1.0) + point(1.0, 2.0));
        END_FUNCTION;
        END_SCHEMA;
      EXPRESS
    end

    describe "textDocument/codeAction" do
      it "offers and applies a quick fix for a missing END_ keyword" do
        broken = "SCHEMA broken;\nENTITY thing;\n  x : REAL;\nEND_SCHEMA;\n"
        uri = "file:///broken.exp"
        _status, messages = run_session([
                                          open_doc(uri, broken),
                                          request(2, "textDocument/codeAction",
                                                  { "textDocument" => { "uri" => uri },
                                                    "range" => text_range(3, 0, 3, 10),
                                                    "context" => { "diagnostics" => [] } }),
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        actions = messages.find { |message| message["id"] == 2 }["result"]
        action = actions.find { |candidate| candidate["title"].include?("END_ENTITY") }
        expect(action).to include("kind" => "quickfix", "isPreferred" => true)
        edits = action.dig("edit", "changes", uri)
        fixed = apply_changes(broken, edits)
        expect(fixed).to include("END_ENTITY;")
        expect { Expressir::Express::Parser.from_exp(fixed) }.not_to raise_error
      end

      it "offers and resolves a dialect quick fix for inline SUPERTYPE OF" do
        dialect_source = <<~EXPRESS
          SCHEMA dia;
          ENTITY sup SUPERTYPE OF (ONEOF(a, b));
          END_ENTITY;
          ENTITY a SUBTYPE OF (sup);
          END_ENTITY;
          ENTITY b SUBTYPE OF (sup);
          END_ENTITY;
          END_SCHEMA;
        EXPRESS
        uri = "file:///dia.exp"
        _status, messages = run_session([
                                          open_doc(uri, dialect_source),
                                          request(2, "textDocument/codeAction",
                                                  { "textDocument" => { "uri" => uri },
                                                    "range" => text_range(1, 0, 1, 5),
                                                    "context" => { "diagnostics" => [] } }),
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        actions = messages.find { |message| message["id"] == 2 }["result"]
        action = actions.find { |candidate| candidate["title"].include?("SUPERTYPE OF") }
        expect(action).to include("kind" => "quickfix")
        expect(action["edit"]).to be_nil

        _status, resolved_messages = run_session([
                                                   open_doc(uri, dialect_source),
                                                   request(2, "codeAction/resolve", action),
                                                   { "jsonrpc" => "2.0", "method" => "exit" },
                                                 ])
        resolved = resolved_messages.find { |message| message["id"] == 2 }["result"]
        edits = resolved.dig("edit", "changes", uri)
        fixed = apply_changes(dialect_source, edits)
        expect(fixed).to include("ENTITY sup;")
        expect(fixed).to include("SUBTYPE_CONSTRAINT sup_constraint FOR sup;")
        expect(fixed).to include("ONEOF(a, b);")
        parsed = Expressir::Express::Parser.from_exp(fixed)
        expect(parsed.schemas.first.subtype_constraints.map(&:id))
          .to eq(["sup_constraint"])
      end

      it "offers and resolves a WHERE label quick fix" do
        uri = "file:///calls.exp"
        bad_line = calls_source.lines.index { |line| line.include?("bad:") }
        _status, messages = run_session([
                                          open_doc(uri, calls_source),
                                          request(2, "textDocument/codeAction",
                                                  { "textDocument" => { "uri" => uri },
                                                    "range" => text_range(bad_line, 4, bad_line, 8),
                                                    "context" => { "diagnostics" => [] } }),
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        actions = messages.find { |message| message["id"] == 2 }["result"]
        action = actions.find { |candidate| candidate["title"].include?("'bad'") }
        expect(action["title"]).to eq("Rename WHERE label 'bad' to WR2")

        _status, resolved_messages = run_session([
                                                   open_doc(uri, calls_source),
                                                   request(2, "codeAction/resolve", action),
                                                   { "jsonrpc" => "2.0", "method" => "exit" },
                                                 ])
        edits = resolved_messages.find { |message| message["id"] == 2 }["result"]
          .dig("edit", "changes", uri)
        fixed = apply_changes(calls_source, edits)
        expect(fixed).to include("WR2: SELF\\shape.origin.y > 0;")
        expect { Expressir::Express::Parser.from_exp(fixed) }.not_to raise_error
      end

      it "filters code actions by the requested kind" do
        uri = "file:///calls.exp"
        bad_line = calls_source.lines.index { |line| line.include?("bad:") }
        _status, messages = run_session([
                                          open_doc(uri, calls_source),
                                          request(2, "textDocument/codeAction",
                                                  { "textDocument" => { "uri" => uri },
                                                    "range" => text_range(bad_line, 4, bad_line, 8),
                                                    "context" => { "only" => ["refactor"] } }),
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        expect(messages.find { |message| message["id"] == 2 }["result"]).to eq([])
      end
    end

    it "lists and resolves reference-count code lenses" do
      _status, messages = run_session([
                                        open_doc("file:///alpha.exp", ALPHA),
                                        open_doc("file:///beta.exp", BETA),
                                        request(2, "textDocument/codeLens",
                                                { "textDocument" => { "uri" => "file:///alpha.exp" } }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      lenses = messages.find { |message| message["id"] == 2 }["result"]
      expect(lenses.map { |lens| lens.dig("data", "name") })
        .to include("alpha", "point", "colour")
      point_lens = lenses.find { |lens| lens.dig("data", "name") == "point" }

      _status, resolved_messages = run_session([
                                                 open_doc("file:///alpha.exp", ALPHA),
                                                 open_doc("file:///beta.exp", BETA),
                                                 request(2, "codeLens/resolve", point_lens),
                                                 { "jsonrpc" => "2.0", "method" => "exit" },
                                               ])
      resolved = resolved_messages.find { |message| message["id"] == 2 }["result"]
      expect(resolved["command"]).to include(
        "title" => "2 references",
        "command" => "expressir.showReferences",
      )
      expect(resolved["command"]["arguments"].last.size).to eq(2)
    end

    it "adds parameter-name inlay hints for calls and constructors" do
      uri = "file:///geo.exp"
      _status, messages = run_session([
                                        open_doc(uri, hint_source),
                                        request(2, "textDocument/inlayHint",
                                                { "textDocument" => { "uri" => uri },
                                                  "range" => text_range(0, 0, 20, 0) }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      hints = messages.find { |message| message["id"] == 2 }["result"]
      make_start = position_of(hint_source, "make(1.0")
      v_hint = hints.find { |hint| hint["label"] == "v:" }
      expect(v_hint).to include("kind" => 2)
      expect(v_hint["position"]).to eq(
        "line" => make_start["line"],
        "character" => make_start["character"] + "make(".length,
      )
      labels = hints.map { |hint| hint["label"] }
      expect(labels).to include("v:", "n:", "value:", "x:", "y:")
      expect(labels.count("v:")).to eq(1)
    end

    it "links interface schemas, interface items and remark URLs" do
      linked = <<~EXPRESS
        SCHEMA linked;
        -- see https://example.org/docs
        USE FROM alpha (point);
        END_SCHEMA;
      EXPRESS
      _status, messages = run_session([
                                        open_doc("file:///alpha.exp", ALPHA),
                                        open_doc("file:///linked.exp", linked),
                                        request(2, "textDocument/documentLink",
                                                { "textDocument" => { "uri" => "file:///linked.exp" } }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      links = messages.find { |message| message["id"] == 2 }["result"]
      expect(links.map { |link| link["target"] }).to contain_exactly(
        "file:///alpha.exp", "file:///alpha.exp", "https://example.org/docs"
      )
      schema_link = links.find { |link| link["tooltip"] == "Open schema alpha" }
      expect(schema_link["range"]["start"]).to eq("line" => 2, "character" => 9)
      url_link = links.find { |link| link["target"].start_with?("https://") }
      url_start = linked.lines[1].index("https://")
      expect(url_link["range"]["start"]).to eq("line" => 1, "character" => url_start)
    end

    it "reports signature help with the active parameter" do
      uri = "file:///geo.exp"
      _status, messages = run_session([
                                        open_doc(uri, hint_source),
                                        request(2, "textDocument/signatureHelp",
                                                { "textDocument" => { "uri" => uri },
                                                  "position" => cursor_after(hint_source, "make(1.0, ") }),
                                        request(3, "textDocument/signatureHelp",
                                                { "textDocument" => { "uri" => uri },
                                                  "position" => cursor_after(hint_source, "ABS(") }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      make_help = messages.find { |message| message["id"] == 2 }["result"]
      expect(make_help["signatures"].first["label"])
        .to eq("make(v : REAL; n : INTEGER) : REAL")
      expect(make_help["activeParameter"]).to eq(1)
      expect(make_help["signatures"].first["parameters"].map { |p| p["label"] })
        .to eq(["v : REAL", "n : INTEGER"])
      abs_help = messages.find { |message| message["id"] == 3 }["result"]
      expect(abs_help["signatures"].first["label"]).to eq("ABS(value)")
      expect(abs_help["activeParameter"]).to eq(0)
    end

    it "returns nested selection ranges" do
      _status, messages = run_session([
                                        open_doc("file:///alpha.exp", ALPHA),
                                        request(2, "textDocument/selectionRange",
                                                { "textDocument" => { "uri" => "file:///alpha.exp" },
                                                  "positions" => [position_of(ALPHA, "point")] }),
                                        { "jsonrpc" => "2.0", "method" => "exit" },
                                      ])
      chain = messages.find { |message| message["id"] == 2 }["result"].first
      expect(chain["range"]).to eq(
        "start" => { "line" => 1, "character" => 7 },
        "end" => { "line" => 1, "character" => 12 },
      )
      ranges = []
      node = chain
      while node
        ranges << node["range"]
        node = node["parent"]
      end
      expect(ranges.length).to be >= 3
      ranges.each_cons(2) do |child, parent|
        expect(parent["start"]["line"]).to be <= child["start"]["line"]
        expect(parent["end"]["line"]).to be >= child["end"]["line"]
      end
      expect(ranges.last["start"]).to eq("line" => 0, "character" => 0)
      expect(ranges.last["end"]).to eq("line" => ALPHA.lines.length, "character" => 0)
    end

    describe "declaration, typeDefinition and implementation" do
      it "returns the declaration of the symbol at the cursor" do
        _status, messages = run_session([
                                          open_doc("file:///alpha.exp", ALPHA),
                                          open_doc("file:///beta.exp", BETA),
                                          request(2, "textDocument/declaration",
                                                  { "textDocument" => { "uri" => "file:///beta.exp" },
                                                    "position" => position_of(BETA, "origin : point")
                                                      .merge("character" => 11) }),
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        result = messages.find { |message| message["id"] == 2 }["result"]
        expect(result["uri"]).to eq("file:///alpha.exp")
        expect(result["range"]["start"]["line"]).to eq(1)
      end

      it "returns the type declaration of an attribute or alias" do
        _status, messages = run_session([
                                          open_doc("file:///alpha.exp", ALPHA),
                                          open_doc("file:///beta.exp", BETA),
                                          request(2, "textDocument/typeDefinition",
                                                  { "textDocument" => { "uri" => "file:///beta.exp" },
                                                    "position" => position_of(BETA, "origin : point") }),
                                          request(3, "textDocument/typeDefinition",
                                                  { "textDocument" => { "uri" => "file:///beta.exp" },
                                                    "position" => position_of(BETA, "tint : hue") }),
                                          request(4, "textDocument/typeDefinition",
                                                  { "textDocument" => { "uri" => "file:///alpha.exp" },
                                                    "position" => position_of(ALPHA, "x : REAL") }),
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        point_type = messages.find { |message| message["id"] == 2 }["result"]
        expect(point_type["uri"]).to eq("file:///alpha.exp")
        expect(point_type["range"]["start"]["line"]).to eq(1)
        colour_type = messages.find { |message| message["id"] == 3 }["result"]
        expect(colour_type["uri"]).to eq("file:///alpha.exp")
        expect(colour_type["range"]["start"]["line"]).to eq(5)
        expect(messages.find { |message| message["id"] == 4 }["result"]).to be_nil
      end

      it "lists subtype entities as implementations" do
        uri = "file:///calls.exp"
        _status, messages = run_session([
                                          open_doc(uri, calls_source),
                                          request(2, "textDocument/implementation",
                                                  { "textDocument" => { "uri" => uri },
                                                    "position" => position_of(calls_source, "base") }),
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        locations = messages.find { |message| message["id"] == 2 }["result"]
        lines = locations.map { |location| location["range"]["start"]["line"] }
        expected = ["ENTITY shape", "ENTITY circle", "ENTITY box"].map do |prefix|
          calls_source.lines.index { |line| line.start_with?(prefix) }
        end
        expect(lines).to match_array(expected)
      end
    end

    describe "call hierarchy" do
      it "prepares an item and answers incoming and outgoing calls" do
        uri = "file:///calls.exp"
        _status, messages = run_session([
                                          open_doc(uri, calls_source),
                                          request(2, "textDocument/prepareCallHierarchy",
                                                  { "textDocument" => { "uri" => uri },
                                                    "position" => position_of(calls_source, "middle") }),
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        item = messages.find { |message| message["id"] == 2 }["result"]
        expect(item).to include("name" => "middle", "kind" => 12, "uri" => uri)
        expect(item["data"]).to include("uri" => uri)

        _status, call_messages = run_session([
                                               open_doc(uri, calls_source),
                                               request(2, "callHierarchy/incomingCalls",
                                                       { "item" => item }),
                                               { "jsonrpc" => "2.0", "method" => "exit" },
                                             ])
        incoming = call_messages.find { |message| message["id"] == 2 }["result"]
        expect(incoming.map { |call| call.dig("from", "name") }).to eq(["top"])
        call_position = position_of(calls_source, "middle(q)")
        expect(incoming.first["fromRanges"].first["start"])
          .to eq(call_position)

        top_position = position_of(calls_source, "top")
        _status, top_messages = run_session([
                                              open_doc(uri, calls_source),
                                              request(2, "textDocument/prepareCallHierarchy",
                                                      { "textDocument" => { "uri" => uri },
                                                        "position" => top_position }),
                                              { "jsonrpc" => "2.0", "method" => "exit" },
                                            ])
        top_item = top_messages.find { |message| message["id"] == 2 }["result"]
        _status, outgoing_messages = run_session([
                                                   open_doc(uri, calls_source),
                                                   request(2, "callHierarchy/outgoingCalls",
                                                           { "item" => top_item }),
                                                   { "jsonrpc" => "2.0", "method" => "exit" },
                                                 ])
        outgoing = outgoing_messages.find { |message| message["id"] == 2 }["result"]
        expect(outgoing.map { |call| call.dig("to", "name") })
          .to contain_exactly("middle", "leaf")
      end
    end

    describe "range and on-type formatting" do
      it "formats only declarations intersecting the range" do
        _status, messages = run_session([
                                          open_doc("file:///alpha.exp", ALPHA),
                                          request(2, "textDocument/rangeFormatting",
                                                  { "textDocument" => { "uri" => "file:///alpha.exp" },
                                                    "range" => text_range(1, 0, 4, 12),
                                                    "options" => { "tabSize" => 4,
                                                                   "insertSpaces" => true } }),
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        edits = messages.find { |message| message["id"] == 2 }["result"]
        expect(edits.size).to eq(1)
        expect(edits.first["range"]["start"]).to eq("line" => 1, "character" => 0)
        expect(edits.first["newText"]).to include("    x : REAL;")
        formatted = apply_changes(ALPHA, edits)
        expect(formatted).not_to eq(ALPHA)
        expect { Expressir::Express::Parser.from_exp(formatted) }.not_to raise_error
      end

      it "re-indents the current line after a trigger character" do
        source = "SCHEMA ind;\nENTITY point;\n  x : REAL;\nEND_ENTITY;\nEND_SCHEMA;\n"
        _status, messages = run_session([
                                          open_doc("file:///ind.exp", source),
                                          request(2, "textDocument/onTypeFormatting",
                                                  { "textDocument" => { "uri" => "file:///ind.exp" },
                                                    "position" => { "line" => 2, "character" => 12 },
                                                    "ch" => ";",
                                                    "options" => { "tabSize" => 4,
                                                                   "insertSpaces" => true } }),
                                          request(3, "textDocument/onTypeFormatting",
                                                  { "textDocument" => { "uri" => "file:///ind.exp" },
                                                    "position" => { "line" => 3, "character" => 11 },
                                                    "ch" => ";",
                                                    "options" => { "tabSize" => 4,
                                                                   "insertSpaces" => true } }),
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        edits = messages.find { |message| message["id"] == 2 }["result"]
        expect(edits).to contain_exactly(
          "range" => { "start" => { "line" => 2, "character" => 0 },
                       "end" => { "line" => 2, "character" => 2 } },
          "newText" => "    ",
        )
        expect(messages.find { |message| message["id"] == 3 }["result"]).to eq([])
      end
    end

    describe "pull diagnostics" do
      it "answers full and unchanged document diagnostic reports" do
        uri = "file:///alpha.exp"
        _status, messages = run_session([
                                          open_doc(uri, ALPHA),
                                          request(2, "textDocument/diagnostic",
                                                  { "textDocument" => { "uri" => uri } }),
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        report = messages.find { |message| message["id"] == 2 }["result"]
        expect(report).to include("kind" => "full", "items" => [])
        expect(report["resultId"]).to be_a(String)

        _status, unchanged_messages = run_session([
                                                    open_doc(uri, ALPHA),
                                                    request(2, "textDocument/diagnostic",
                                                            { "textDocument" => { "uri" => uri },
                                                              "previousResultId" => report["resultId"] }),
                                                    { "jsonrpc" => "2.0", "method" => "exit" },
                                                  ])
        unchanged = unchanged_messages.find { |message| message["id"] == 2 }["result"]
        expect(unchanged).to eq("kind" => "unchanged",
                                "resultId" => report["resultId"])
      end

      it "reports workspace diagnostics for every open document" do
        broken = "SCHEMA broken;\nENTITY thing\nEND_SCHEMA;\n"
        _status, messages = run_session([
                                          open_doc("file:///alpha.exp", ALPHA),
                                          open_doc("file:///broken.exp", broken),
                                          request(2, "workspace/diagnostic",
                                                  { "previousResultIds" => [] }),
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        report = messages.find { |message| message["id"] == 2 }["result"]
        expect(report["items"].map { |item| item["uri"] })
          .to contain_exactly("file:///alpha.exp", "file:///broken.exp")
        broken_item = report["items"].find { |item| item["uri"] == "file:///broken.exp" }
        expect(broken_item["kind"]).to eq("full")
        expect(broken_item["items"].first["severity"]).to eq(1)
      end
    end

    describe "workspace file events" do
      it "renames a schema and its interface clauses on willRenameFiles" do
        files = [{ "oldUri" => "file:///alpha.exp",
                   "newUri" => "file:///omega.exp" }]
        _status, messages = run_session([
                                          open_doc("file:///alpha.exp", ALPHA),
                                          open_doc("file:///beta.exp", BETA),
                                          request(2, "workspace/willRenameFiles",
                                                  { "files" => files }),
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        changes = messages.find { |message| message["id"] == 2 }["result"]["changes"]
        expect(changes.keys).to contain_exactly("file:///alpha.exp",
                                                "file:///beta.exp")
        renamed_alpha = apply_changes(ALPHA, changes["file:///alpha.exp"])
        renamed_beta = apply_changes(BETA, changes["file:///beta.exp"])
        expect(renamed_alpha).to include("SCHEMA omega;")
        expect(renamed_beta).to include("USE FROM omega (point, colour AS hue);")
        expect(Expressir::Express::Parser.from_exp(renamed_alpha).schemas.first.id)
          .to eq("omega")
        expect(Expressir::Express::Parser.from_exp(renamed_beta)
                 .schemas.first.interfaces.first.schema.id).to eq("omega")
      end

      it "moves an open document to its new URI on didRenameFiles" do
        notification = { "jsonrpc" => "2.0", "method" => "workspace/didRenameFiles",
                         "params" => { "files" => [{ "oldUri" => "file:///alpha.exp",
                                                     "newUri" => "file:///omega.exp" }] } }
        _status, messages = run_session([
                                          open_doc("file:///alpha.exp", ALPHA),
                                          notification,
                                          request(2, "textDocument/documentSymbol",
                                                  { "textDocument" => { "uri" => "file:///omega.exp" } }),
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        expect(symbol_names(messages, 2)).to include("alpha", "point")
      end

      it "reloads a changed watched file and closes a deleted one" do
        Dir.mktmpdir do |dir|
          path = File.join(dir, "watched.exp")
          uri = "file://#{path}"
          File.write(path, "SCHEMA broken;\nENTITY thing\nEND_SCHEMA;\n")
          _status, messages = run_session([
                                            open_doc(uri, ALPHA),
                                            { "jsonrpc" => "2.0",
                                              "method" => "workspace/didChangeWatchedFiles",
                                              "params" => { "changes" => [{ "uri" => uri,
                                                                            "type" => 2 }] } },
                                            { "jsonrpc" => "2.0", "method" => "exit" },
                                          ])
          diagnostics = messages.select do |message|
            message["method"] == "textDocument/publishDiagnostics"
          end
          expect(diagnostics.first["params"]["diagnostics"]).to eq([])
          expect(diagnostics.last["params"]["diagnostics"].first["severity"]).to eq(1)

          _status, deleted_messages = run_session([
                                                    open_doc(uri, ALPHA),
                                                    { "jsonrpc" => "2.0",
                                                      "method" => "workspace/didChangeWatchedFiles",
                                                      "params" => { "changes" => [{ "uri" => uri,
                                                                                    "type" => 3 }] } },
                                                    request(2, "textDocument/documentSymbol",
                                                            { "textDocument" => { "uri" => uri } }),
                                                    { "jsonrpc" => "2.0", "method" => "exit" },
                                                  ])
          expect(deleted_messages.find { |message| message["id"] == 2 }["result"]).to eq([])
          cleared = deleted_messages.select do |message|
            message["method"] == "textDocument/publishDiagnostics"
          end
          expect(cleared.last["params"]["diagnostics"]).to eq([])
        end
      end
    end

    describe "workspace/configuration" do
      it "requests configuration and registers watchers on initialized" do
        _status, messages = run_session([
                                          request(1, "initialize",
                                                  { "capabilities" => {
                                                    "workspace" => {
                                                      "configuration" => true,
                                                      "didChangeWatchedFiles" => {
                                                        "dynamicRegistration" => true,
                                                      },
                                                    },
                                                  } }),
                                          { "jsonrpc" => "2.0", "method" => "initialized",
                                            "params" => {} },
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        config_request = messages.find { |message| message["method"] == "workspace/configuration" }
        expect(config_request["params"]["items"]).to eq([{ "section" => "expressir" }])
        register = messages.find do |message|
          message["method"] == "client/registerCapability"
        end
        expect(register["params"]["registrations"].first["method"])
          .to eq("workspace/didChangeWatchedFiles")
      end

      it "applies the configuration response to dialect diagnostics" do
        dialect_source = <<~EXPRESS
          SCHEMA dia;
          ENTITY sup SUPERTYPE OF (ONEOF(a, b));
          END_ENTITY;
          ENTITY a SUBTYPE OF (sup);
          END_ENTITY;
          ENTITY b SUBTYPE OF (sup);
          END_ENTITY;
          END_SCHEMA;
        EXPRESS
        _status, messages = run_session([
                                          request(1, "initialize",
                                                  { "capabilities" => {
                                                    "workspace" => { "configuration" => true },
                                                  } }),
                                          { "jsonrpc" => "2.0", "method" => "initialized",
                                            "params" => {} },
                                          { "jsonrpc" => "2.0", "id" => "expressir-1",
                                            "result" => [{ "dialect" => "10303-11:2004" }] },
                                          open_doc("file:///dia.exp", dialect_source),
                                          request(2, "textDocument/diagnostic",
                                                  { "textDocument" => { "uri" => "file:///dia.exp" } }),
                                          { "jsonrpc" => "2.0", "method" => "exit" },
                                        ])
        report = messages.find { |message| message["id"] == 2 }["result"]
        expect(report["items"].map { |item| item["code"] })
          .to include("check_dialect_deprecated")
      end
    end
  end
end
