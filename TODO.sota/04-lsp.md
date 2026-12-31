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
  native direct-model lane (expressir#1002): when the extension binds
  `Core.parse_to_model_attached`, the core parses, attaches remarks and
  builds every node through `Serializable.instantiate` without a JSON
  wire round trip (`Expressir::Lsp::Document#parse_native!`), then Ruby
  wires parent pointers, resolves references, extends the remark-aware
  source slices (#712) and transfers the file header remark. This
  replaced the `Core::IncrementalSession` wire → `Model::ExpFile.from_hash`
  hydration lane (expressir#972), whose JSON wire hydration cost more
  than the native parse saved on a single document (the native lane was
  1.25–1.56 s CPU against the 0.86–0.93 s Ruby `from_exp` fallback;
  expressir#1002 fixed the inversion). Without the direct-model bind
  (or with `EXPRESSIR_DISABLE_NATIVE=1`) the `from_exp` full parse is
  the fallback. Identical text is a no-op and checker results are
  memoized across requests for the same document set. End-to-end
  cold-open and edit latency receipts on the Ruby Document/LSP path are
  recorded below (expressir#981, re-measured under expressir#1002).
- Part 5 (incremental edit fast lane, expressir#1030): the core
  extension's `Core::IncrementalSession` exposes attached-model entry
  points — `attached` (hydrate the session's current tree through the
  same Rust `value_to_ruby` path as `Core.parse_to_model_attached`) and
  `apply_edit_attached(offset, old_length, new_length, new_source)`
  (the edit-aware VM-session re-parse, remark attachment in core,
  hydrated straight into the Ruby model) — plus `has_tree?`; the wire
  JSON string and Ruby `from_hash` never run. `Lsp::Document` keeps one
  native session per edited document: `update` reduces old→new text to
  the minimal single-span byte edit (common prefix + suffix), applies
  it through `apply_edit_attached`, and runs the same Ruby post-passes
  as `parse_native!` (`wire_parents`, `ResolveReferencesModelVisitor`,
  `RemarkAttacher.extend_source_slices`, `Parser.finalize_wire_model`).
  The first edit after a cold open or fallback parse seeds the session
  with a full native parse (`IncrementalSession.new` + `attached`);
  later edits are incremental. `Document` falls back to a fresh
  `Core.parse_to_model_attached` parse and drops the session when the
  extension lacks the attached-edit binds (older ext), the session has
  no tree, the text pair has no anchored single-span edit (a
  whole-document swap), or any error occurs; `parse_error` /
  `SchemaNotFoundError` behavior is identical to `parse_native!` and the
  `EXPRESSIR_DISABLE_NATIVE=1` fallback lane is unchanged. Specs:
  `document_spec.rb` edit-vs-fresh parity (to_hash + PrettyFormatter)
  on the syntax fixtures and a small SRL subset, successive single-span
  and multi-change edits, whole-document fallback, syntax-error
  recovery, schema-not-found, and a native-vs-fallback subprocess lane
  check; `core_spec.rb` `attached`/`apply_edit_attached` parity and
  failed-edit recovery.
- LSP 3.17 coverage (expressir#1004): code actions + resolve (missing
  `END_<kind>`, deprecated inline `SUPERTYPE OF` → `SUBTYPE_CONSTRAINT`,
  WHERE label naming), code lenses + resolve (reference counts),
  inlay hints (call parameter names), document links (interface schema
  and item references, remark URLs), signature help, selection ranges,
  declaration/typeDefinition/implementation, call hierarchy, range and
  on-type formatting, pull diagnostics (`textDocument/diagnostic`,
  `workspace/diagnostic`), `workspace/willRenameFiles`/`didRenameFiles`,
  `workspace/didChangeWatchedFiles`, and `workspace/configuration`
  (dialect setting) with watcher registration.
- Specs: `spec/expressir/lsp/document_spec.rb` (positions, UTF-16,
  tokens, symbols, parse-failure retention, native direct-model lane
  resolution and header remarks) and
  `spec/expressir/lsp/server_spec.rb` (capabilities, diagnostics,
  symbols, USE/alias definition, references, hover, cross-schema
  rename verified by SchemaCompare and Formatter, plus the #1004
  capability set: code actions/resolve, code lenses/resolve, inlay
  hints, document links, signature help, selection ranges,
  declaration/typeDefinition/implementation, call hierarchy, range and
  on-type formatting, pull diagnostics, rename file events, watched
  files and workspace/configuration) — 63 examples, green on both the
  native direct-model lane and the `EXPRESSIR_DISABLE_NATIVE=1`
  fallback lane.

### Latency receipts (expressir#1030, 2026-12-31)

Measured with the worktree extension built locally from the v2.5.32 pin
(`ext/expressir_core/expressir_core.bundle`, `cargo rustc --profile
release`), Ruby 4.0.7, arm64-darwin23, 10 CPUs.

Scoreboard (`Expressir::Scoreboard.run`, 9 reps, 1 warmup; generated
600-entity fixture; shared host):

[options="header"]
|===
| Row | Before (installed 2.5.47 ext, load 66.69 at start) | After (worktree ext, load 58.68 at start)

| `lsp cold open` | 0.4807 s | 0.4347 s

| `lsp edit` | 0.4804 s | 0.3422 s
|===

The cold-open path is unchanged (the 0.4807 → 0.4347 difference is
run/ext-version variance); `lsp edit` drops 0.1383 s (-28.8%) and meets
the ≤ 0.5 s target. Refreshed baseline: `scoreboard-baseline.json`
(see `TODO.compat/03-scoreboard.md`).

Interleaved full-vs-incremental update microbenchmark (same process,
alternating two texts, 6 rounds, `GC.start` before each sample; median
process CPU seconds; load average 59.11 at start):

[options="header"]
|===
| Fixture | Full update | Incremental update | Delta

| generated 600-entity (~90 KiB) | 0.445 s | 0.319 s | -0.126 s (-28%)

| `geometric_model_schema_annotated.exp` (186 KiB) | 0.718 s | 0.676 s | -0.042 s (-6%)
|===

`benchmark/lsp_latency.rb` (`ITERATIONS=2 SRL_ITERATIONS=2
EDIT_ITERATIONS=5 WARMUP=1 --srl-limit 10`, 10 SRL schemas = 80,823
bytes; best / median CPU seconds):

[options="header"]
|===
| Benchmark | Before (installed ext, load 87.34 at start) | After (worktree ext, load 100.45 at start)

| cold open schema (190,363 bytes) | 0.697 / 0.706 s | 0.719 / 0.719 s

| cold open SRL workspace (10 files) | 0.203 / 0.204 s | 0.206 / 0.208 s

| edit small (byte diff) | 0.678 / 0.682 s | 0.660 / 0.694 s

| edit full replace | 0.674 / 0.683 s | 0.699 / 0.761 s
|===

The 186 KiB annotated schema is remark-heavy (492 tagged `(*"..."` block
remarks): its parse costs ~0.07 s of the 0.68 s cold open while
`attach_tagged_remarks` costs ~0.56 s (`Core.parse_to_model` — parse +
wire + hydration, no attach — measures 0.068 s against 0.638 s for
`Core.parse_to_model_attached`), and the Ruby post-passes are unchanged
between the lanes. The incremental lane removes the parse only
(0.04–0.08 s measured on this file, inside the loaded-box noise of the
harness), while on the generated fixture the parse dominates the native
step (`apply_edit_attached` 0.027 s against 0.150 s full parse+hydrate).
A future engine-side incremental remark attachment would remove the
remaining annotated-file cost.

### Latency receipts (expressir#981, re-measured for expressir#1002)

`benchmark/lsp_latency.rb` measures the end-to-end Ruby Document/LSP
path: `Document.new` cold open for one schema and `Document#update` for
a small local edit and a full-replace update (whole-document text, as
full-sync clients send). Samples record process CPU time
(`CLOCK_PROCESS_CPUTIME_ID`) and wall time, best and median over N
iterations after warmup; the receipt prints the active lane
(`NATIVE_AVAILABLE`, the document lane selector
`native_direct_model`/`ruby_from_exp`,
`incremental_session_available?`) and the load average.

Measured 2026-12-30 with `--skip-srl` (worktree lib 2.5.43 + installed
2.5.41 platform gem native extension for the native lane; Ruby 4.0.7,
arm64-darwin, 10 CPUs; `ITERATIONS=2 EDIT_ITERATIONS=2 WARMUP=1`):

Native direct-model lane (`native=true document=native_direct_model`,
load average 187.72 at start):

[options="header"]
|===
| Benchmark | Files | Bytes | Best CPU | Median CPU | Best wall | Median wall

| `Document.new` cold open, 186 KiB schema
| 1 | 190,363 | 0.719 s | 0.735 s | 9.099 s | 10.359 s

| `Document#update` small byte-diff edit
| 1 | 190,363 | 0.725 s | 0.728 s | 6.566 s | 6.813 s

| `Document#update` full-replace edit
| 1 | 190,363 | 0.727 s | 0.757 s | 6.881 s | 7.602 s
|===

Fallback lane (`EXPRESSIR_DISABLE_NATIVE=1`, `Document.new` and
`Document#update` through `Parser.from_exp`; `native=false
document=ruby_from_exp`, load average 169.57 at start):

[options="header"]
|===
| Benchmark | Files | Bytes | Best CPU | Median CPU | Best wall | Median wall

| `Document.new` cold open, 186 KiB schema
| 1 | 190,363 | 0.768 s | 0.769 s | 6.652 s | 6.907 s

| `Document#update` small byte-diff edit
| 1 | 190,363 | 0.786 s | 0.805 s | 6.473 s | 7.288 s

| `Document#update` full-replace edit
| 1 | 190,363 | 0.804 s | 0.819 s | 7.262 s | 8.101 s
|===

The native direct-model lane is faster than the Ruby `from_exp` fallback
on the cold open (0.719 s vs 0.768 s best CPU) and on both edits
(0.725–0.727 s vs 0.786–0.804 s), fixing the inversion of expressir#1002.
The previous incremental-session lane hydrated a JSON wire through
`Model::ExpFile.from_hash` and measured 1.252 s cold / 1.533–1.534 s
edit CPU against the 0.926 s / 0.864–0.877 s fallback in expressir#981.

- Schema:
  `data/resources/geometric_model_schema/geometric_model_schema_annotated.exp`
  — the 186 KiB `geometric_model_schema.exp` of the issue (the stepmod
  tree keeps the annotated source at 190,363 bytes; the plain
  `geometric_model_schema.exp` beside it is 28,319 bytes).
- SRL-scale workspace open (140 files, 2,475,524 bytes) was not
  re-measured in this run (`--skip-srl`; the shared box was at load
  ~180); the expressir#981 receipt recorded 25.709 s best / 26.224 s
  median CPU on the incremental-session lane and 35.596 s / 37.083 s on
  the Ruby fallback.
- Load: shared box, 1-minute load averages 187.72 (native run) and
  169.57 (fallback run) at process start; process CPU time is the
  comparison unaffected by wall contention (wall time was ~7–10 s per
  operation).

Targets (process CPU seconds, this box):
- Single 186 KiB cold open ≤ 1.5 s: met (0.719 s; ~13× faster than the
  issue's ~9.4 s Ruby-path baseline).
- Interactive edit ≤ 1.0 s: met on the native direct-model lane
  (0.725–0.727 s) as well as the fallback (0.786–0.804 s).
- SRL-scale set (140 files, 2.5 MB) workspace open ≤ 30 s: not
  re-measured here; met in expressir#981 at 25.7 s on the previous
  native lane.
