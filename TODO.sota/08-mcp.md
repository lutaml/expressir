# TODO.sota/08 — MCP server (the engine as agent tools)

Status: done (expressir#1039).

## Goal

Expose the full Expressir engine over the Model Context Protocol (MCP): a
stdio JSON-RPC 2.0 server (`expressir mcp`) whose tools are deterministic,
schema-grounded, network-free operations an agent host can call for EXPRESS
parsing, checking, evaluation, Part 21/28 validation, interop, sessions and
LSP queries.

## Surface

Command: `expressir mcp` (`Expressir::Commands::Mcp` ->
`Expressir::Mcp::Server`). Transport: newline-delimited JSON-RPC 2.0 on
stdin/stdout; logs never go to stdout (engine writes to `$stdout` during a
tool call are routed to `$stderr`). Methods: `initialize` (protocol versions
2025-03-26 and 2024-11-05 echoed; unknown requests answered 2025-03-26;
capabilities `{tools: {listChanged: false}}`), `ping`, `tools/list`,
`tools/call`. Notifications (e.g. `notifications/initialized`) are accepted
silently. JSON-RPC errors: -32700 parse error, -32600 invalid request, -32601
unknown method, -32602 unknown tool / invalid params. Tool failures
(preconditions, EXPRESS parse errors, engine errors) return
`{content: [{type: "text", text: ...}], isError: true}`.

Tools (23, `lib/expressir/mcp/tools/`):

| Tool | Engine |
|---|---|
| `parse_schema` | Parser.from_exp / from_file / from_files; inventory or model wire |
| `check` | Express::Checker (native `check_model_hash` or Ruby walk), dialect |
| `format` | Express::Formatter / native `format_model_hash`, `no_remarks`, `keep_untagged_remarks` |
| `validate_population` | P21::Validator (clause 12), short names |
| `validate_population_semantic` | Eval::Population (WHERE/UNIQUE/global rules) |
| `type_population` | P21::Typing (9.2.5) |
| `xref` | Core.xref native, Ruby port fallback |
| `compare` | SchemaCompare + ChangeClassification, optional PATCH_SCHEMA |
| `patch` | Express::PatchSchema + PrettyFormatter |
| `interop` | Interop::JsonSchema, Owl, Express::Xsd, ExpressgSvg, UmlXmi |
| `evaluate` | Eval::Expression / Builtins / Interpreter / Rules / Population |
| `p28` | P28::Xsd, P28::Uos emit/parse, P28::Document parse |
| `remarks` | Core.scan_remarks native, RemarkScanner fallback |
| `session` | Core::IncrementalSession native, Ruby reparse fallback; new/apply_edit/wire/close/list/edit |
| `schema_inventory` | Inventory (counts, names, interfaces) |
| `coverage` | Coverage::Report (native `coverage_model_hash` or Ruby) |
| `concat_schema` | Core.concat_schema native, Concatenator fallback |
| `flatten_schema` | Shtolo (native `flatten_schema` or Ruby stages) |
| `slice_schema` | Express::Slicer (minimal declaration closure as short-form EXPRESS + manifest) |
| `migrate` | Express::DialectMigration (ISO 10303-11 1994 <-> 2004 edition migration) |
| `lsp_symbols` | LSP Document symbols (native `lsp_symbols` or Ruby) |
| `lsp_inventory` | Core.lsp_inventory native, Ruby model walk fallback |
| `lsp_rename_edits` | LSP Workspace rename (position) + Core.lsp_rename_edits / Ruby rows (symbol_path) |

Both lanes work: every native delegation has a Ruby fallback, and session
edits survive a failed parse through a full re-parse on the next edit.

## Layout

* `lib/expressir/mcp.rb` — namespace autoloads.
* `lib/expressir/mcp/server.rb` — stdio loop, dispatch, JSON-RPC errors.
* `lib/expressir/mcp/tool_registry.rb` — tool catalog and CallToolResult
  shaping (`isError` mapping).
* `lib/expressir/mcp/tool.rb` — tool descriptor base class.
* `lib/expressir/mcp/inputs.rb` — source/path/population/configuration/wire
  argument resolution and validation.
* `lib/expressir/mcp/values.rb` — JSON <-> `Eval::Values` conversion.
* `lib/expressir/mcp/inventory.rb`, `xref.rb`, `rename_edits.rb` — shared
  helpers (Ruby fallbacks for native-only or LSP surfaces).
* `lib/expressir/mcp/tools/*.rb` — one class per tool.
* `lib/expressir/commands/mcp.rb` — CLI command.

## Specs

* `spec/expressir/mcp/server_spec.rb` — initialize/ping/notifications,
  protocol version echo/fallback, tools/list, newline framing, malformed JSON
  recovery, unknown method/tool, invalid request, isError results.
* `spec/expressir/mcp/tool_registry_spec.rb` — every tool success and error
  paths via in-process `ToolRegistry` with real engine calls on fixtures.
* `spec/expressir/commands/mcp_spec.rb` — CLI help lists `mcp`;
  `expressir mcp` serves initialize and tools/list over stdin/stdout.

## Docs

* `docs/_guides/cli/mcp-server.adoc` — client configuration, transport,
  tool catalog, examples, errors, engine lanes.
* README CLI section mentions `expressir mcp`.
