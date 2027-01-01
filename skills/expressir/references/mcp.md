# Expressir MCP server

MCP tools over the Expressir engine: parse, check, format, evaluate,
population validation, xref, compare, patch, interop exports, ISO 10303-28
bindings, remarks, incremental edit sessions, schema inventory, coverage,
interface concat/flatten/slice and LSP queries.

## Transports

### stdio (default)

```sh
expressir mcp
```

Newline-delimited JSON-RPC 2.0 on stdin/stdout; nothing but protocol
responses is written to stdout. Methods: `initialize`, `ping`, `tools/list`,
`tools/call`; notifications (e.g. `notifications/initialized`) are accepted
silently.

Client configuration (copy `examples/mcp.json` to `.mcp.json`):

```json
{"mcpServers":{"expressir":{"command":"expressir","args":["mcp"]}}}
```

Or: `claude mcp add expressir -- expressir mcp`.

Protocol versions echoed when requested: `2024-11-05`, `2025-03-26`,
`2025-06-18`, `2025-11-25`; other requested versions are answered with
`2025-03-26`.

### Streamable HTTP (`--http`)

```sh
expressir mcp --http                    # http://127.0.0.1:8081/mcp
expressir mcp --http --port 9000 --token-env EXPRESSIR_MCP_TOKEN
```

MCP Streamable HTTP on a single endpoint (`/mcp`), loopback by default with
the same Origin check, optional bearer token, `--max-body` and `--timeout`
controls as `expressir serve`:

- `POST /mcp` — JSON-RPC request, notification or batch. Requests answer
  `200 application/json` with a JSON-RPC response; notifications (only)
  answer `202 Accepted` with an empty body. `initialize` opens a session and
  returns the `Mcp-Session-Id` response header; send it on every later
  request. Batches return a JSON array of responses.
- `GET /mcp` — optional server-to-client SSE stream (`Accept:
  text/event-stream`, `Mcp-Session-Id` required); the server sends `:`
  keepalive comments until the client disconnects or the server stops.
- `DELETE /mcp` — terminates the session (`204 No Content`); later requests
  with the old id answer `404`.
- `MCP-Protocol-Version` header is validated when present: unsupported
  versions answer `400`, and a version different from the session's
  negotiated version answers `400`. HTTP sessions negotiate among
  `2025-03-26`, `2025-06-18` and `2025-11-25` (a request for an older
  version over HTTP falls back to `2025-03-26`).
- Errors on the endpoint are JSON-RPC error envelopes: `-32700` parse error
  (HTTP 400), `-32600` invalid request (HTTP 400), `-32001` session not found
  (HTTP 404), `-32602` invalid params (unknown tool, bad `tools/call` shape),
  `-32601` unknown method. Tool execution failures stay normal `tools/call`
  results with `isError: true`.

Each session owns its own tool registry, so the stateful `session` editing
tool is isolated per MCP session. At most 128 sessions are kept (least
recently used evicted).

Client configuration for the HTTP transport (start the server first):

```json
{
  "mcpServers": {
    "expressir": {
      "type": "http",
      "url": "http://127.0.0.1:8081/mcp"
    }
  }
}
```

## Tools

| Tool | Purpose |
|---|---|
| `parse_schema` | Parse source/path(s) into a compact inventory or the full model wire (`format: "wire"`). |
| `check` | Semantic checker (`Checker`): eeng check-p11 notes, expression type checks, dialect diagnostics (`1994`/`2004`). |
| `format` | Format source, path or a model wire; `no_remarks`, `keep_untagged_remarks`. |
| `validate_population` | ISO 10303-21 clause 12 exchange-structure validation. |
| `validate_population_semantic` | Entity WHERE rules over subtypes, UNIQUE rules, global RULEs. |
| `type_population` | ISO 10303-11 9.2.5 instance typing and typing issues. |
| `xref` | eengine-style per-instance cross-reference report. |
| `compare` | SchemaCompare deltas and change classification; `patch: true` adds the PATCH_SCHEMA. |
| `patch` | Apply a PATCH_SCHEMA to a base schema. |
| `interop` | Render to `json_schema`, `owl`, `xsd`, `expressg` (SVG) or `xmi`. |
| `evaluate` | Evaluate an expression, builtin, schema function, WHERE-rule check or population check. |
| `p28` | ISO 10303-28 `xsd`, `uos_emit`, `uos_parse`, `document_parse`. |
| `remarks` | Scan tail and embedded remarks with byte positions, lines, tags and formats. |
| `session` | Incremental edit session: `new`, `apply_edit`, `wire`, `close`, `list`, `edit`. |
| `schema_inventory` | Per-schema counts, declaration names, interfaces and totals. |
| `coverage` | Documentation coverage overall, per directory and file. |
| `concat_schema` | Concatenate the interface closure of a root schema file. |
| `flatten_schema` | Flatten an input to an ISO 10303-11:1994 longform schema (SHTOLO). |
| `slice_schema` | Extract the minimal declaration closure (slice) of a root schema as short-form EXPRESS with a dependency manifest; `metadata: "dim"` adds a DIM 0.2 schema-level document. |
| `migrate` | Migrate an EXPRESS schema between ISO 10303-11:1994 and :2004 editions, returning the text and clause-cited diagnostics. |
| `decompose_schema` | Split a longform schema into modular short-form schemas with USE FROM / REFERENCE FROM interfaces. |
| `check_equivalence` | Semantic equivalence between a short-form closure and its longform, with clause-cited differences. |
| `lsp_symbols` | Document symbols in LSP DocumentSymbol shape. |
| `lsp_inventory` | Declarations and resolved references of a document. |
| `lsp_rename_edits` | Rename edits for a declaration and its references. |

Every tool returns a single text content block whose text is a JSON object;
tool input/engine failures return `{"content":[{"type":"text","text":"..."}],"isError":true}`.

## Example over HTTP

```sh
# 1. initialize -> read Mcp-Session-Id from the response headers
curl -si -X POST http://127.0.0.1:8081/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"curl","version":"1"}}}'

# 2. tools/call with the session id
curl -s -X POST http://127.0.0.1:8081/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -H 'Mcp-Session-Id: <session-id>' \
  -H 'MCP-Protocol-Version: 2025-06-18' \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"parse_schema","arguments":{"source":"SCHEMA demo; END_SCHEMA;"}}}'
```

## Registry metadata

`server.json` at the repository root describes the server for the official
MCP registry schema (`2025-12-11`): name `io.github.expressir/expressir`,
RubyGems package `expressir`, stdio transport (`expressir mcp`).
