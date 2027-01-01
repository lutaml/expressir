# Expressir HTTP JSON API

Start the server (loopback by default, OpenAPI 3.1 at `GET /openapi.json`,
committed contract in `docs/openapi.yaml`):

```sh
expressir serve                                  # http://127.0.0.1:8080
expressir serve --port 9000 --max-body 2097152 --timeout 30
expressir serve --token-env EXPRESSIR_API_TOKEN  # require Authorization: Bearer <value>
expressir serve --config service.yml             # hosted validation service config
```

CLI options:

| Option | Default | Meaning |
|---|---|---|
| `--host` | `127.0.0.1` | Bind address (loopback by default) |
| `--port` | `8080` | TCP port (`0` picks an ephemeral port) |
| `--max-body` | `10485760` | Request body limit in bytes (HTTP 413 beyond it) |
| `--timeout` | `60` | Per-request socket read timeout and handler execution timeout in seconds (`0` disables) |
| `--token-env` | `EXPRESSIR_HTTP_TOKEN` when set | Environment variable holding the required bearer token |
| `--allow-origin` | none | Comma-separated extra `Origin` values allowed by the Origin check |
| `--config` | `EXPRESSIR_SERVE_CONFIG` when set | YAML hosted service config: `auth.tokens`, `rate_limit`, `hosted`, `server.*`; explicit flags override the file |

The Origin check always allows absent `Origin` headers (non-browser clients)
and localhost origins (`http://localhost[:port]`, `http://127.0.0.1[:port]`,
`http://[::1][:port]`, https variants); any other `Origin` is rejected with
403 `forbidden_origin`. `GET /v1/health` never requires a token.

## Conventions

- Requests are `POST` with `Content-Type: application/json` and a JSON object
  body. `GET /v1/health` and `GET /openapi.json` are the only GET routes.
- Tool endpoints take the same fields as their MCP tools and return the tool
  result object directly (no envelope), as `application/json; charset=utf-8`.
- Responses are deterministic bytes; HTTP responses carry no wall-clock
  headers. `Accept`/`HEAD` are supported on GET routes; responses always send
  `Connection: close`.
- Errors use `{"error":{"code":"...","message":"...","type":"..."}}` (`type`
  is present for tool/engine failures).

### Status codes

| Status | `error.code` | Cause |
|---|---|---|
| 400 | `invalid_json` | Body is not valid JSON |
| 400 | `invalid_request` | Body is not a JSON object |
| 400 | `invalid_input` | Tool precondition failed (missing/malformed input, unknown format, missing file, invalid receipt options) |
| 401 | `unauthorized` | Bearer token required but missing or wrong (`WWW-Authenticate: Bearer`) |
| 403 | `forbidden_origin` | `Origin` header not allowed |
| 404 | `not_found` | Unknown path |
| 405 | `method_not_allowed` | Wrong method (`Allow` header lists the valid ones) |
| 408 | `request_timeout` | Client did not finish sending the request within `--timeout` |
| 413 | `payload_too_large` | Body exceeds `--max-body` |
| 415 | `unsupported_media_type` | Non-JSON `Content-Type` |
| 422 | `engine_error` | EXPRESS parse failure or engine error on the supplied input |
| 429 | `rate_limited` | Rate limit exceeded (hosted `rate_limit` configured); `Retry-After` and `RateLimit-*` headers |
| 500 | `internal_error` | Unexpected server error |
| 504 | `timeout` | Handler exceeded `--timeout` |

## Endpoints

### `GET /v1/health`

```json
{"status":"ok","service":"expressir","version":"2.5.52"}
```

### `GET /openapi.json`

Serves `docs/openapi.yaml` parsed and serialized as JSON.

### `POST /v1/parse` — `parse_schema`

Fields: `source` | `path` | `paths` (any one), `format`: `inventory`
(default) or `wire`.

```sh
curl -s -X POST http://127.0.0.1:8080/v1/parse -H 'Content-Type: application/json' -d '{
  "source": "SCHEMA demo; ENTITY e; x : INTEGER; END_ENTITY; END_SCHEMA;"
}'
```

Returns `{"format":"inventory","schemas":[...],"totals":{...}}`, or with
`"format":"wire"` returns `{"format":"wire","schemas":[...],"wire":{...}}`
(the lutaml model hash usable as `format`'s `wire` input).

### `POST /v1/check` — `check`

Fields: `source` | `path` | `paths`, optional `dialect`: `"1994"` or
`"2004"`, optional `format`: `"json"` (default) or `"sarif"`, optional
`artifact_path` (SARIF with inline `source` only; a label for the
`artifactLocation` URI, no file read), optional `manifest` / `stepmod`
(closure resolution for `path`).

Returns `{"valid":bool,"errors":[...],"warnings":[...],"notes":[...]}` where
each note is `{"id","severity","schema","message"}`. With
`format: "sarif"` the response is a deterministic SARIF 2.1.0 document
(`Content-Type: application/sarif+json; charset=utf-8`) matching
`expressir validate check --format sarif`; `artifact_path` sets the
artifact URI (default `<schema id>.exp` for inline source).

### `POST /v1/format` — `format`

Fields: `source` | `path` | `wire`, optional booleans `no_remarks` (default
false) and `keep_untagged_remarks` (default false). Returns
`{"format":"express","text":"...","no_remarks":false,"keep_untagged_remarks":false}`.

### `POST /v1/validate` — population validation

Fields: `mode` plus one schema input (`schema_source` or `schema_path`) and
one population input (`population_source`, `population_path`, or
`population` as a Part 21 JSON interchange object or its JSON string),
optional `short_names` map.

| `mode` | MCP tool | Result |
|---|---|---|
| `exchange` (default) | `validate_population` | `{"valid","errors","warnings","notes"}` — clause 12 exchange structure |
| `semantic` | `validate_population_semantic` | `{"valid","findings"}` — WHERE/UNIQUE/RULE, findings have `kind`, `instance`, `rule_id`, `message` |
| `typing` | `type_population` | `{"valid","instances"}` — each instance has `id`, `keywords`, `entities`, `issues` |

### `POST /v1/evaluate` — `evaluate`

Fields mirror the MCP `evaluate` tool: `kind` (`expression` default,
`builtin`, `function`, `rules`, `population`), `expression`, `builtin`,
`function`, `arguments`, `variables`, schema (`source` / `path` /
`schema_source` / `schema_path`), population (`population_source` /
`population_path` / `population`), `short_names`.

```sh
curl -s -X POST http://127.0.0.1:8080/v1/evaluate -H 'Content-Type: application/json' \
  -d '{"kind":"expression","expression":"1 + 2"}'
# {"kind":"expression","value":3}
```

### `POST /v1/compare` — `compare`

Fields: `base_source` | `base_path`, `revised_source` | `revised_path`,
optional `patch` boolean (default false). Returns `base`, `revised`,
`counts` (`added`/`removed`/`changed`), `deltas` (`op`, `path`,
`classification`) and, with `patch: true`, the derived `patch` text.

### `POST /v1/interop` — `interop`

Fields: `source` | `path`, `format` (required: `json_schema`, `owl`, `xsd`,
`expressg`, `xmi`), optional `schema` id (multi-schema input) and `base_iri`
(OWL). Returns `{"format","schema","document"}`; for `json_schema`,
`document` is the JSON Schema object, otherwise the rendered text.

### `POST /v1/p28` — `p28`

Fields: `operation` (required: `xsd`, `uos_emit`, `uos_parse`,
`document_parse`) plus the operation inputs:
`schema_source`/`schema_path` (aliases `source`/`path`),
`population_source`/`population_path`/`population`,
`xml`/`xml_path`, `configuration`/`configuration_path`, `inline_base`, `id`,
`schema_ref`, `target_namespace`, `prefix`, `configuration_ref`.

### `POST /v1/receipt` — validation receipt

Fields: `paths` (non-empty array of EXPRESS file paths on the server),
`path` (single path), or `sources` (non-empty array of
`{"path": "demo.exp", "source": "SCHEMA ..."}` inline EXPRESS sources,
mutually exclusive with `paths`/`path`; the only receipt input in hosted
mode); optional `dialect` (`"1994"`/`"2004"`), `timestamp` (default
`false`; `true` adds `generated_at`), `sign_key` (path to an Ed25519
private key PEM on the server).

The response body is the canonical receipt JSON itself (same bytes as
`expressir receipt --no-timestamp` for the same files). Inline `sources`
entries record their `path` label only (default `source-<n>.exp`; must be
a normalized relative path) and never read a server file; the text is
staged temporarily and yields bytes identical to a local file with the
same name and content. Re-running with unchanged input yields identical
bytes.

```sh
curl -s -X POST http://127.0.0.1:8080/v1/receipt -H 'Content-Type: application/json' \
  -d '{"paths":["schema.exp"]}'
curl -s -X POST http://127.0.0.1:8080/v1/receipt -H 'Content-Type: application/json' \
  -d '{"sources":[{"path":"schema.exp","source":"SCHEMA demo; END_SCHEMA;"}]}'
```

### `POST /v1/schema/inventory` — `schema_inventory`

Fields: `source` | `path` | `paths`. Returns `{"schemas":[...],"totals":{...}}`.

## Hosted validation service

`expressir serve --config service.yml` (or `EXPRESSIR_SERVE_CONFIG`) loads a
self-hostable hosted service configuration:

```yaml
hosted: true
server: { host: 0.0.0.0, port: 8080, max_body: 2097152, timeout: 60 }
auth:
  tokens:
    - tenant: demo
      token_env: EXPRESSIR_TOKEN_DEMO   # or token_file: /path, or literal token
rate_limit: { requests: 120, window_seconds: 60 }
```

- **Tenancy**: bearer tokens map to tenant ids (constant-time compare);
  authenticated responses carry `X-Expressir-Tenant`. `auth.tokens` takes
  precedence over `EXPRESSIR_HTTP_TOKEN`; explicit `--token-env` overrides the
  token map. `GET /v1/health` stays public.
- **Rate limit**: per-tenant (or per-IP when unauthenticated) token bucket.
  Successful responses carry `RateLimit-Limit`, `RateLimit-Remaining`,
  `RateLimit-Reset`; exhausted buckets answer 429 `rate_limited` with
  `Retry-After`. State is in-process.
- **Hosted mode**: `hosted: true` rejects every server-side path input
  (`path`, `paths`, `schema_path`, `population_path`, `base_path`,
  `revised_path`, `xml_path`, `configuration_path`, `manifest`, `stepmod`,
  `sign_key`) with 400 `invalid_input`; send inline `source`/`sources`.
- **Reference deployment**: `Dockerfile`, `docker-compose.yml`,
  `deploy/service.example.yml`, `deploy/smoke.rb` (smoke test comparing a
  live service with the local CLI). Explicit CLI flags override the file;
  defaults keep local `expressir serve` behavior unchanged.

## Security notes

- Default bind is loopback (`127.0.0.1`). Binding a non-loopback host without
  a token prints a warning to stderr; put authentication in front of it
  (`--token-env VAR` / `EXPRESSIR_HTTP_TOKEN` / config `auth.tokens`) and keep
  `--allow-origin` minimal.
- `path`/`paths`/`xml_path`/`sign_key` inputs read files on the server host
  by design (a local engine service). Use `hosted: true` in the hosted config
  to reject them; do not expose the server to untrusted networks without
  authentication and filesystem scoping.
- No telemetry or outbound network access is performed by the server.
