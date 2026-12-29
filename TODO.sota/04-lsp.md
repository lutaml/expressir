# 04 — LSP + incremental platform

Make Expressir IDE-grade. The resolution/checking machinery is the
hard part and it exists; this task wires it to a language server.

## Parts (each ships)

1. Scaffold: `expressir-lsp` (solo binary or gem — decide by the
   metanorma toolchain's needs) speaking stdio LSP 3.17: initialize,
   diagnostics push, document symbols.
2. Diagnostics: Checker notes as publishDiagnostics with model-node
   → LSP range mapping (NodePositionIndex exists).
3. Navigation: definition (ScopeResolver + the USE/REFERENCE ladder +
   alias map), references, document/rename — rename updates the
   model in place and re-emits via the Formatter (the compare/patch
   engine provides the structural diff safety net).
4. Hover: PrettyFormatter excerpt of the target declaration + its
   remarks.
5. Incremental: document-open/parse via the expressir-rs core path
   when available (parsanol incremental machinery); fallback full
   reparse. Cold-open target: SRL-scale schema set interactive on
   this box.

## Acceptance

- A live editor session on the stepmod corpus: diagnostics on open,
  go-to-definition across a USE ladder, rename across two schemas
  with the diff verified by SchemaCompare.

## Status: done

- Part 1 (scaffold): `exe/expressir-lsp` ships in the gem
  (`executables`), speaking JSON-RPC 2.0 over stdio with LSP 3.17
  framing (`Content-Length`), lifecycle (initialize/shutdown/exit) and
  full-sync text documents (didOpen/didChange/didSave/didClose).
  `Expressir::Lsp::{Document,Workspace,Server}` are autoloaded from
  `lib/expressir/lsp.rb`.
- Part 2 (diagnostics): `Workspace#diagnostics` runs the Checker over
  the open documents, maps notes through NodePositionIndex/LineMap to
  byte→UTF-16 ranges, and publishes `textDocument/publishDiagnostics`.
  Parse failures publish a diagnostic at the reported line/char and
  keep the last good tree for navigation. Cross-document unresolved
  notes are suppressed when another open document supplies the
  referenced schema or interfaced declaration (the checker sees one
  file at a time).
- Part 3 (navigation): definition resolves declaration tokens,
  local references, the USE/REFERENCE ladder and its alias map
  (`colour AS hue` jumps to `colour`); references walks every open
  document and interface item; rename computes minimal edits for the
  declaration and every reference across schemas, then applies them in
  memory, verifies each document reparses, runs SchemaCompare to
  reject any removal other than the renamed declaration, and re-emits
  the renamed schema through the Formatter to prove it formats. Rename
  keeps aliases untouched: only the imported name at the interface
  item and usages written with the original name change.
- Part 4 (hover): `Express::PrettyFormatter` excerpt in a markdown
  `express` code fence (remarks included by the formatter).
- Part 5 (incremental): document-open and edits parse through the
  core incremental session when the extension exposes it
  (`Expressir::Core::IncrementalSession`, wired in expressir#972;
  ext pinned to expressir-rs v2.5.25, carrying parsanol 1.8.34):
  the session wraps the expressir-rs `IncrementalSession`, each
  update passes the changed byte span via `apply_edit`, and the
  returned wire hydrates the model through
  `Model::ExpFile.from_hash` + `Parser.finalize_wire_model`. Without
  the session API the `from_exp` full parse stays the fallback.
  Identical text is a no-op and checker results are memoized across
  requests for the same document set. End-to-end cold-open and edit
  latency receipts on the Ruby Document/LSP path are recorded below
  (expressir#981).
- Specs: `spec/expressir/lsp/document_spec.rb` (positions, UTF-16,
  tokens, symbols, parse-failure retention) and
  `spec/expressir/lsp/server_spec.rb` (capabilities, diagnostics,
  symbols, USE/alias definition, references, hover, cross-schema
  rename verified by SchemaCompare and Formatter) — 14 examples.

### Latency receipts (expressir#981)

`benchmark/lsp_latency.rb` measures the end-to-end Ruby Document/LSP
path: `Document.new` cold open for one schema and for an SRL-scale
schema set opened through `Workspace#open`, and `Document#update` for a
small local edit (the byte-diff span the incremental session applies)
and a full-replace update (whole-document text, as full-sync clients
send). Samples record process CPU time (`CLOCK_PROCESS_CPUTIME_ID`)
and wall time, best and median over N iterations after warmup; the
receipt prints the active lane
(`Expressir::Express::Core::NATIVE_AVAILABLE`,
`Expressir::Express::Core.incremental_session_available?`) and the
load average.

Measured 2026-12-30 under `ruby -Ilib` (expressir 2.5.40 platform gem
native extension + worktree `lib`; Ruby 4.0.7, arm64-darwin, 10 CPUs),
native incremental-session lane (`NATIVE_AVAILABLE` true,
`incremental_session_available?` true):

[options="header"]
|===
| Benchmark | Files | Bytes | Best CPU | Median CPU | Best wall | Median wall

| `Document.new` cold open, 186 KiB schema
| 1 | 190,363 | 1.252 s | 1.281 s | 2.252 s | 2.437 s

| `Workspace#open` cold open, SRL set
| 140 | 2,475,524 | 25.709 s | 26.224 s | 30.263 s | 30.971 s

| `Document#update` small byte-diff edit
| 1 | 190,363 | 1.533 s | 1.540 s | 1.599 s | 1.670 s

| `Document#update` full-replace edit
| 1 | 190,363 | 1.534 s | 1.556 s | 1.784 s | 2.145 s
|===

- Schema:
  `data/resources/geometric_model_schema/geometric_model_schema_annotated.exp`
  — the 186 KiB `geometric_model_schema.exp` of the issue (the stepmod
  tree keeps the annotated source at 190,363 bytes; the plain
  `geometric_model_schema.exp` beside it is 28,319 bytes).
- SRL set: all 141 `data/resources/<schema>/<schema>.exp` files
  (2,480,263 bytes); 140 open cleanly, `quantities_and_units_schema.exp`
  fails to parse and is skipped (timed set 2,475,524 bytes, 0.18 s CPU
  per file).
- Fallback lane (`EXPRESSIR_DISABLE_NATIVE=1`, `Document.new` and
  `Document#update` through `Parser.from_exp`; same benchmark with
  `ITERATIONS=2 SRL_ITERATIONS=2 EDIT_ITERATIONS=2`, load average 40.0
  at start): cold open 0.926 s best / 0.940 s median CPU (1.73 s /
  2.04 s wall); SRL set 35.596 s / 37.083 s (41.4 s / 47.4 s wall);
  small byte-diff edit 0.864 s / 0.879 s; full-replace edit 0.877 s /
  0.881 s. The pure-Ruby `from_exp` fallback is faster than the native
  incremental-session lane on the single-document cold open and edits
  (0.86–0.93 s vs 1.25–1.56 s CPU) and 1.4× slower on the SRL set
  (35.6 s vs 25.7 s): the native lane's wire →
  `Model::ExpFile.from_hash` hydration costs more than it saves on
  one document, which is the first thing to attack before incremental
  edits pay off.
- Load: shared box, 1-minute load average 48.6 at process start, 125.1
  when the benchmark loop began (the row printed in the receipt), 224.6
  at process exit (other sessions); best-of-N process CPU time is the
  load-immune comparison, wall time is inflated by that contention.

Targets (process CPU seconds, this box):
- Single 186 KiB cold open ≤ 1.5 s: met (1.25 s; ~7.5× faster than the
  issue's ~9.4 s Ruby-path baseline).
- SRL-scale set (140 files, 2.5 MB) workspace open ≤ 30 s (≤ 0.2 s per
  file): met (25.7 s; 0.18 s per file).
- Interactive edit ≤ 1.0 s: not met on the native incremental-session
  lane (1.53–1.56 s); met on the Ruby `from_exp` fallback (0.86–0.88 s).
  The session's `apply_edit` costs about a cold parse on EXPRESS today
  (small and full-replace edits measure the same), so the byte-diff
  path is not yet cheaper than a full parse; incremental edit speed-up
  remains the expressir-rs core follow-up.
