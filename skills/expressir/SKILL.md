---
name: expressir
description: Use Expressir to parse, validate, check, format, compare, evaluate and export ISO 10303-11 EXPRESS schemas and ISO 10303-21/28 STEP data through the expressir CLI, the stdio or Streamable HTTP MCP server (expressir mcp / expressir mcp --http), or the expressir serve HTTP JSON API.
license: BSD-2-Clause
compatibility: Requires the Expressir Ruby gem (Ruby >= 3.2) and its expressir CLI. The HTTP service tier and MCP Streamable HTTP transport use only Ruby stdlib at runtime.
metadata:
  author: Ribose Inc.
  website: "https://www.expressir.org"
---

# Expressir

Expressir is the deterministic EXPRESS (ISO 10303-11) and STEP
(ISO 10303-21/28) engine: a parser, semantic checker, formatter, evaluator,
Part 21 population validator, schema differ and interop exporter (JSON Schema,
OWL/Turtle, XSD, EXPRESS-G SVG, UML/XMI) with a clause-cited validation
receipt. The same engine is exposed through the `expressir` CLI, a Model
Context Protocol server over stdio or Streamable HTTP, and a local HTTP JSON
API with a committed OpenAPI 3.1 contract.

Use this skill whenever a task involves EXPRESS schemas (`.exp`), Part 21
exchange files (`.p21`), Part 28 XML, schema diffs and patches, schema
validation receipts, or exposing the Expressir engine to an agent or service.

## Choose the interface

| Need | Use |
|---|---|
| One-off shell or CI job | `expressir` CLI |
| Give an MCP agent tools (stdio) | `expressir mcp` |
| Give a remote MCP agent tools | `expressir mcp --http` (Streamable HTTP at `/mcp`, loopback by default) |
| JSON API for scripts/services | `expressir serve` (`http://127.0.0.1:8080`, OpenAPI at `/openapi.json`) |
| Ruby library | `require "expressir"` |

Install: `gem install expressir` (Ruby >= 3.2). The native Rust core ships
prebuilt; the pure-Ruby fallback works when it is unavailable.

## CLI workflows

### Validate a schema

```sh
expressir validate load schema.exp          # parse + version presence
expressir validate check schema.exp         # eeng check-p11 semantic notes; exits 1 on errors
expressir validate check --format sarif --output report.sarif schema.exp
expressir validate remarks schema.exp       # remark anchor/scope rules
expressir validate ascii schema.exp         # ASCII-only content
```

### Fix violations

```sh
expressir format schema.exp -o formatted.exp
expressir fix schema.exp -o fixed.exp              # rewrite self-schema-qualified references
expressir cleanup-parens schema.exp              # drop redundant parentheses in WHERE rules
expressir validate check fixed.exp
```

Formatting is stable: formatting twice yields identical bytes. `--profile iso`
(default) or `--profile elf` selects the formatter profile.

### Slice schemas

```sh
expressir slice schema.exp --roots entity_name --output slice.exp
expressir slice schema.exp --roots entity_name --metadata slice.manifest.json
expressir slice schema.exp --select selection.yml \
  --metadata slice.dim.json --metadata-format dim
```

`expressir slice` emits the minimal declaration closure of the requested roots
across local declarations and `USE FROM` / `REFERENCE FROM` interfaces as
short-form EXPRESS (aliases and remarks preserved) plus an optional dependency
manifest or DIM 0.2 metadata. The MCP tool is `slice_schema`.

### Compare schemas

```sh
expressir compare base.exp revised.exp --output changes.json --patch base-patch.exp
expressir patch base.exp base-patch.exp --output patched.exp
expressir compare-arm-mim base_arm.exp revised_arm.exp base_mim.exp revised_mim.exp
expressir changes validate changes.json
```

### Interop exports

```sh
expressir export-json-schema schema.exp -o schema.json
expressir export-owl schema.exp -o schema.ttl
expressir export-uml-xmi schema.exp -o schema.xmi
expressir export-expressg-svg schema.exp -o schema.svg
expressir xsd schema.exp -o schema.xsd
expressir p28 xsd schema.exp -o p28.xsd
expressir p28 emit schema.exp population.p21 -o data.uos.xml
expressir p28 parse schema.exp data.uos.xml
```

### Receipts

```sh
expressir receipt --no-timestamp schema.exp > receipt.json   # byte-deterministic
expressir verify-receipt receipt.json schema.exp            # digest, findings and optional signature
expressir receipt --sign key.pem schema.exp > signed.json
```

### Evaluate

Evaluation (expressions, builtins, schema functions, WHERE rules and
populations) is available through the MCP `evaluate` tool and
`POST /v1/evaluate`; the most common CLI path is `validate check` for static
findings and `expressir population validate MANIFEST` for datasets.

## MCP server

Stdio (default), for a project `.mcp.json` (copy `examples/mcp.json`):

```json
{"mcpServers":{"expressir":{"command":"expressir","args":["mcp"]}}}
```

Or register it: `claude mcp add expressir -- expressir mcp`.

Streamable HTTP (`POST`/`GET`/`DELETE` on `http://127.0.0.1:8081/mcp`,
`initialize` returns `Mcp-Session-Id`; default loopback only):

```sh
expressir mcp --http                 # http://127.0.0.1:8081/mcp
expressir mcp --http --port 9000 --token-env EXPRESSIR_MCP_TOKEN
```

The server exposes 25 tools (`parse_schema`, `check`, `format`,
`validate_population`, `validate_population_semantic`, `type_population`,
`xref`, `compare`, `patch`, `interop`, `evaluate`, `p28`, `remarks`,
`session`, `schema_inventory`, `coverage`, `concat_schema`, `flatten_schema`,
`slice_schema`, `migrate`, `decompose_schema`, `check_equivalence`, `lsp_symbols`,
`lsp_inventory`, `lsp_rename_edits`). Tool failures return
`isError: true`; malformed requests return JSON-RPC errors. Registry metadata
ships in `server.json`. See [references/mcp.md](references/mcp.md).

## HTTP JSON API

`expressir serve` starts a local JSON API whose POST endpoints mirror the MCP
tools with the same request fields and result objects:

| Endpoint | MCP tool |
|---|---|
| `POST /v1/parse` | `parse_schema` |
| `POST /v1/check` | `check` (`format: "sarif"` also returns SARIF 2.1.0; `artifact_path` labels inline SARIF results) |
| `POST /v1/format` | `format` |
| `POST /v1/validate` (`mode`: `exchange` default, `semantic`, `typing`) | `validate_population` / `validate_population_semantic` / `type_population` |
| `POST /v1/evaluate` | `evaluate` |
| `POST /v1/compare` | `compare` |
| `POST /v1/interop` | `interop` |
| `POST /v1/p28` | `p28` |
| `POST /v1/receipt` | validation receipt (server-side `paths`/`path` or inline `sources`) |
| `POST /v1/schema/inventory` | `schema_inventory` |
| `GET /v1/health` | liveness (always public) |
| `GET /openapi.json` | OpenAPI 3.1 contract (`docs/openapi.yaml`) |

Quick check:

```sh
expressir serve &                      # http://127.0.0.1:8080
curl -s http://127.0.0.1:8080/v1/health
curl -s -X POST http://127.0.0.1:8080/v1/check \
  -H 'Content-Type: application/json' \
  -d '{"source":"SCHEMA demo; ENTITY e; x : INTEGER; END_ENTITY; END_SCHEMA;"}'
```

Errors are `{"error":{"code":"...","message":"...","type":"..."}}` with HTTP
statuses 400 (invalid input/JSON), 401 (bearer token), 403 (Origin), 404, 405,
413 (body over `--max-body`), 415 (media type), 422 (engine error), 429
(rate limit), 500, 504 (execution timeout). Full contract:
[references/http-api.md](references/http-api.md) and `docs/openapi.yaml`.

### Hosted validation service

For CI and remote agents, `expressir serve --config service.yml` (or
`EXPRESSIR_SERVE_CONFIG`) loads a hosted deployment config:

- `auth.tokens`: bearer tokens mapped to tenants
  (`token_env`/`token_file`/`token`); authenticated responses carry
  `X-Expressir-Tenant`.
- `rate_limit`: per-tenant token bucket (`requests` per `window_seconds`);
  responses carry `RateLimit-*` headers and excess requests answer 429
  `rate_limited` with `Retry-After`.
- `hosted: true`: rejects server-side path inputs with 400 `invalid_input`
  and accepts inline content only.

```sh
# Deterministic inline receipt (byte-identical to `expressir receipt --no-timestamp`)
curl -s -X POST http://127.0.0.1:8080/v1/receipt \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"sources":[{"path":"demo.exp","source":"SCHEMA demo; END_SCHEMA;"}]}'

# SARIF report matching `expressir validate check --format sarif`
curl -s -X POST http://127.0.0.1:8080/v1/check \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"source":"SCHEMA bad; ENTITY e; a : LIST [5:2] OF STRING; END_ENTITY; END_SCHEMA;","format":"sarif","artifact_path":"bad.exp"}'
```

The reference container recipe ships in the repository: `Dockerfile`,
`docker-compose.yml`, `deploy/service.example.yml` and `deploy/smoke.rb`.
Local `expressir serve` behavior is unchanged without `--config`.

## Workflows

### Validate a schema and report violations

1. `POST /v1/check` (or `expressir validate check`): `valid`, `errors`,
   `warnings`, `notes` with clause-cited note ids.
2. For each error, `POST /v1/parse` with `format: "wire"` to inspect the
   declaration, then `POST /v1/format` with `no_remarks: true` or apply a
   patch.
3. Re-run `check`; expect `valid: true`.

### Change a schema safely

1. `POST /v1/compare` with `base_source`/`revised_source` and
   `patch: true`: `deltas` carry `op`, `path`, `classification`; `patch` is the
   PATCH_SCHEMA.
2. Apply to a file with `expressir patch base.exp base-patch.exp` or the MCP
   `patch` tool, then re-run `check` and `format`.

### Validate STEP data

- Exchange structure (ISO 10303-21 clause 12): `POST /v1/validate` with
  `mode: "exchange"` and `schema_source` + `population_source`.
- Semantic rules (WHERE over subtypes, UNIQUE, global RULE):
  `mode: "semantic"`; failures list `kind`, `instance`, `rule_id`.
- Instance typing (ISO 10303-11 9.2.5): `mode: "typing"`.

### Generate diagrams and interop artifacts

`POST /v1/interop` with `format` in `json_schema`, `owl`, `xsd`, `expressg`
(SVG text), `xmi`; use `base_iri` for OWL. `POST /v1/p28` with
`operation: "xsd" | "uos_emit" | "uos_parse" | "document_parse"`.

### Produce an auditable receipt

`POST /v1/receipt` with `paths: ["schema.exp"]` (or `sources:
[{"path":"schema.exp","source":"..."}]` for inline text; the hosted service
accepts only inline `sources`) and `timestamp: false` (default) returns
canonical JSON bytes identical for identical inputs and byte-identical to
`expressir receipt --no-timestamp` for the same file. The receipt records
file SHA-256 digests, clause-cited findings and a `receipt_digest`; verify
offline with `expressir verify-receipt`.

## Determinism and errors

- Every engine call is deterministic: no telemetry, no network access, no
  wall-clock fields in API responses (`/v1/receipt` adds `generated_at` only
  when `timestamp: true`).
- MCP tool failures are `isError: true` tool results; HTTP maps invalid tool
  input to 400 `invalid_input` and EXPRESS parse/engine failures to 422
  `engine_error` with the exception class in `error.type`.
- `expressir serve` and `expressir mcp --http` bind `127.0.0.1` by default.
  Non-loopback binds without a token print a warning — configure
  `--token-env VAR` (or `EXPRESSIR_HTTP_TOKEN`) behind a reverse proxy and
  keep the Origin allow-list tight.

## References

- [HTTP API reference](references/http-api.md)
- [MCP reference](references/mcp.md)
- Sample schema and population: [examples/demo.exp](examples/demo.exp),
  [examples/demo.p21](examples/demo.p21)
