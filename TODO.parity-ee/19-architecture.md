# 19 — End-state architecture: Expressir in Rust, bound to metanorma via lutaml

**Question (2026-09-23): should Expressir ultimately be in Rust, bound to
metanorma via lutaml?**

**Answer: yes as a direction, no as a rewrite.** The end state is
*Rust engine, Ruby presentation* — reached in three milestones, not by
porting everything at once. The binding to metanorma goes through
lutaml's Liquid Drop layer, which is exactly the seam that
already works (expressir#255, #319, #421, #426).

## Current state (v2.4.9, measured)

```
.exp ──► parsanol-rs 0.8.8 (parse, wire tree)
          └─► expressir_core ext (batch, EXSCS1 artifact, warm start)
                └─► instantiate → Expressir::Model (lutaml, Ruby)
                      └─► Checker / Shtolo / formatters (Ruby semantics)
                            └─► Liquid Drops ──► metanorma / suma
```

- Parse is Rust and fast (SRL cold 36 s CPU, SMRL 558 s CPU / 1448
  schemas); parsanol 0.8.8's selective memoization is adopted.
- The measured floor is now the **wire→Ruby-object hydration**
  (71 % of warm CPU) and the overlays (29 %). Rendering (metanorma)
  touches a small fraction of the model.
- Semantics (Checker subset, SHTOLO with the 50-module eengine
  differential, PrettyFormatter, SMRL XML) live in Ruby, eeng-parity
  validated, with Ruby CI harnesses.

## Warm-load re-measure (2026-12-30, expressir#985)

Re-taken on the 132-schema SRL corpus (8,462,233 bytes; the resource
list of iso-10303's `schemas-srl-html.yml`) with expressir 2.5.41
(Ruby 4.0.7), the expressir_core 2.5.40 native extension, and load
average 70-80. Process CPU seconds (`CLOCK_PROCESS_CPUTIME_ID`), two
warm iterations; the first includes model-class loading.

Baseline: the warm load measured **11.5 s CPU**, and 92.6 % of the
`Core::Set#next` hydration was the Ruby-side lutaml
`Serializable.instantiate` path (7.8 s of 8.5 s: walk-seed default
resolution, `#initialize`, dense reset, then the per-attribute absent
pass over every declared attribute); the Rust JSON decode + wire walk
was 0.6 s.

Changes (Ruby only, ext unchanged):

- `ModelElement.instantiate` fast path — sparse deserialization seed +
  the compiled parsed writers (`__assign_parsed_<name>=`), absent
  defaults through lutaml's `seed_absent_attribute`, unknown-key
  errors preserved; non-default registers and classes with their own
  constructor fall back to lutaml's implementation.
- One fused warm walk wires parents and applies both sidecars (remark
  overlay + refs overlay) instead of three full tree walks; the
  traversal reads a per-class cached child-bearing attribute list
  (`ModelElement.traversal_attributes`, Ractor-local cache) instead of
  lutaml's attributes hash per node — 0.245 s vs 0.801 s for the same
  149,611 nodes on SRL.

| phase (SRL 132 schemas, CPU) | before | after |
|---|---|---|
| `Set.open` + `matches_sources` | 0.047 s | 0.049 s |
| `Set#next` hydrate | 8.72 s (8.90 s iter 2) | 1.66 s (1.41 s iter 2) |
| wire parents | 0.51 s | fused below |
| remark overlay | 1.25 s | fused below |
| refs overlay | 0.89 s | fused below |
| parents + overlays (one walk) | — | 0.84 s (0.97 s iter 2) |
| repository + item graph | 0.04 s | 0.01 s |
| **warm load total** | **11.46 s** | **2.56 s (2.43 s iter 2)** |
| `Parser.from_files(compiled_set:)` opaque | 10.40 s | 2.43 s |

Parity evidence: fast vs lutaml instantiate on all 149,611 hydrated
SRL nodes — identical attribute values, classes and `using_default?`
marks (0 diffs); fused vs sequential sidecar application on 153,705
post-overlay nodes (0 diffs, parents complete); `to_hash` equal on a
6-file subset; direct instantiate probes and unknown-key errors match.
Specs: `parser_compiled_schema_set_spec`, `lazy_repository_spec`,
`item_graph_spec`, `wire_hydration_spec` (new), core lazy-set examples.

Rejected directions: overriding `constructs_through_initialize?` alone
(would drop the walk-seed/constructor/dense-reset ~1.9 s of hydrate but
also changes `.new`/`from_hash` construction, which consult it);
changing the sidecar format (JSON parse of the 8.8 MB remark + 6.9 MB
refs sidecars is only 0.05 s — the tree walks were the cost); a full
declared-attribute traversal (0.801 s vs 0.245 s child-bearing walk).

Reproduce: `ruby -Ilib benchmark/warm_hydration.rb --corpus srl132.txt
--root <iso-10303> --set srl.exscs --build --iterations 2`.

Residual floor (not addressable Ruby-side with the frozen ext): of the
1.41 s steady-state `Set#next`, ~0.6 s is the Rust wire work
(`serde_json::from_str` per file over the 31 MB artifact wire,
`strip_end_offsets` over the whole value, per-node RHash + magnus
`funcall` dispatch) and the rest is the Ruby constructor pass plus GC.
Proposed Rust follow-up: store the wire structurally in the bincode
envelope (drop the per-open JSON decode), skip `source_end_offset` in
`value_to_ruby` instead of a `strip_end_offsets` pass, cache the
interned key Symbols, and/or a per-file bulk hydration entry.
*(Superseded by the measured Rust ext follow-up below, expressir#1003.)*

## Rust ext wire follow-up (2026-12-30, expressir#1003)

Re-measured on the same 132-schema SRL corpus (8,462,233 bytes;
149,611 hydrated nodes) with expressir 2.5.43 (main at `d09c351f`;
Ruby 4.0.7) and the
`expressir_core` extension built from the worktree against the pinned
expressir-rs v2.5.29, on a shared box under heavy load (load average
110-180), so absolute CPU seconds drift ~±0.1 s run to run; the A/B
pairs below alternate the baseline and optimized extension builds back
to back. Process CPU seconds (`CLOCK_PROCESS_CPUTIME_ID`).

Changes (extension only, `ext/expressir_core` `src/lib.rs` +
`Cargo.toml`):

- Streaming wire hydration: `Core::Set#next` and `#hydrate_one` drive a
  serde `DeserializeSeed`/`Visitor` over the file's wire JSON text and
  build the Ruby values directly from the JSON events, instead of
  decoding the text into a `serde_json::Value` tree per file and
  walking it with `value_to_ruby`.
- `source_end_offset` is skipped while building each node's attrs (in
  the streaming visitor and in `value_to_ruby`) instead of the
  per-file `strip_end_offsets` pass; the clone-before-hydrate in the
  batch lane and the parse lanes' strip passes are gone. The strip
  remains only before serializing a wire for a Ruby `from_hash`
  consumer (`finish_wire`), where the wire text is the contract.
- Wire attribute keys and the `instantiate` / `instance_variable_set`
  method names are interned once per Symbol (`ClassCache.symbols`),
  and the per-node class-name String allocation is gone.

| phase (SRL 132 schemas, steady-state CPU) | before | after |
|---|---|---|
| `Set#next` hydrate, isolated A/B (median of 7, alternating builds) | 1.134 s | 0.902 s |
| — Rust wire + dispatch (instrumented split) | 0.438-0.479 s | 0.238-0.279 s |
| — Ruby `instantiate` pass (instrumented split) | 0.876-0.916 s | 0.893-0.915 s |
| warm load total (`benchmark/warm_hydration.rb`, iter 2) | 1.89-2.11 s | 1.79-1.94 s |
| `Parser.from_files(compiled_set:)` | 2.01-2.15 s | 1.71-1.89 s |

The isolated `Set#next` A/B (fresh `Set.open` hydration of all 132 files,
repeated per build, alternating baseline/optimized builds) is the
stable comparison: the Rust wire share drops by ~0.22 s (about half),
while the Ruby `instantiate` pass (~0.9 s) and the fused parent +
overlay walk (0.67-0.88 s across runs) are untouched by this change.
The instrumented split attributes each `set.next` to the Ruby side
(`instantiate` with its plan lookup, `finalize_deserialization`,
`clear_mutated_after_parse!`) plus the Rust wire and dispatch. The
steady-state warm load is now dominated by the Ruby constructor pass
and the parents + overlays walk, not by the wire.

Why the structural-wire follow-up is superseded: the wire JSON is now
parsed in one streaming pass fused with Ruby object construction, and
the remaining Rust wire share (~0.24 s) is mostly the Ruby objects
themselves (one Hash with an `aset` per attribute per node, the strings
and arrays, one `instantiate` dispatch per node). Storing the wire
structurally in the bincode envelope (artifact format change plus an
expressir-rs release) would remove only the JSON text tokenization share
of that 0.24 s and cannot avoid building the same Ruby objects.

Parity evidence: warm (streaming) vs cold (batch `value_to_ruby`)
`to_hash` equal on the fixture set; `Set#hydrate_one` vs `Set#next`
equal on all 132 SRL files (0 diffs); null-member state preserved
(`FUNCTION f()` -> `[]`, `FUNCTION g` -> nil) on both lanes; crafted
wires keep the old error classes and messages (unknown attribute
`Lutaml::Model::Error`; missing / non-string `_class` sorted key list),
while `source_end_offset` is skipped and RemarkInfo is constructed
without `_class`. Specs: `parser_compiled_schema_set_spec`,
`lazy_repository_spec`, `core_spec`, `parser_empty_parameter_lists_spec`,
`model_element_warm_hydration_spec`, `item_graph_spec` (37 examples,
0 failures, 1 pending).

## Ruby hydration + overlay follow-up (2026-12-31, expressir#1023)

Re-measured on the same 132-schema SRL corpus (149,611 hydrated nodes,
17,071 remark overlay entries, 31,492 reference overlay entries) with
expressir 2.5.46 (baseline tree at main `ef19edfa`, Ruby 4.0.7), run
through the bundled runtime (`bundle exec`, Gemfile.lock) against the
installed `expressir_core` v2.5.30 native extension
(`expressir-2.5.46-arm64-darwin`). The baseline and optimized runs were
taken back to back on the shared box under similar load (load average
50.33/53.87/65.59 and 50.55/54.09/65.87); the table is the steady warm
iterations (iterations 2-3), process CPU (`CLOCK_PROCESS_CPUTIME_ID`).

| phase (SRL 132 schemas, CPU) | before (#1003) | after (#1023) |
|---|---|---|
| `Set.open` + `matches_sources` | 0.034-0.036 s | 0.034-0.037 s |
| `Set#next` hydrate | 0.844-0.847 s | 0.333-0.377 s |
| `finalize_loaded_file` | 0.002 s | 0.002 s |
| parents + overlays (fused walk) | 0.611-0.685 s | 0.330-0.345 s |
| repository + item graph | 0.002 s | 0.001 s |
| **warm load total** | **1.496-1.570 s** | **0.717-0.749 s** |
| `Parser.from_files(compiled_set:)` opaque | 1.639 s | 0.770 s |

The first warm iteration in a fresh process also autoloads the model
classes and compiles the per-class hydration plans: baseline 2.033 s
(1.329 s hydrate) vs optimized 1.095 s (0.708 s hydrate); the median of
all three warm iterations is 0.749 s. The steady warm load median is
**0.733 s** and the opaque `from_files` call is **0.770 s**, below the
1.0 s SRL target.

Changes (Ruby only; ext unchanged):

- **Compiled wire hydrator** (`ModelElement`): the #985 fast path's
  per-node plan lookup, register resolution, `finalize_deserialization`
  chain and compiled-writer dispatch are replaced by a per-class
  generated `instantiate` (calls the generated
  `__expressir_wire_hydrate__` directly, inlines absent-default seeds)
  and generated `__expressir_wire_hydrate__` instance method (sparse
  state seed, compiled parsed writer stores, enum wrapping, collection
  sentinel guard, unknown-key fallback). The plan is compiled and
  published (frozen/shareable) in the main Ractor; worker Ractors read
  it, and the Ractor-local data-driven pass remains the fallback.
- **Bitmask using-default marks**: sparse-deserialized nodes store
  their using-default marks as one immediate Integer bitmask
  (`@using_default`, bit set = not using default) instead of
  `Hash.new(true)` per node; `ModelElement#using_default?`,
  `#value_set_for`, `#values_set_for` and `#using_default_for` answer
  the same values as lutaml's Hash/nil state, while constructor and
  dense-seeded instances keep lutaml's Hash branches. Per-class attribute
  bit tables are published frozen in `ModelElement.wire_hydration_bits`.
  Hydration allocations drop from 1,015,678 to 742,726 objects per SRL
  load (27 %), removing the per-node Hash and GC pressure.
- **Remark overlay restore** (`RemarkOverlay`): `apply_entry` iterates
  only the captured attributes present, hydrates nested model hashes
  (`RemarkItem`, `InformalPropositionRule` and nested `remark_items`)
  through the class's fast constructor instead of the public setter's
  generic cast (which walked every declared attribute and ran the
  parent-wiring constructor), builds `RemarkInfo` via
  `RemarkInfo.instantiate`, and stores already-typed values through the
  compiled parsed writer (no re-cast). Any unrecognized shape or `_class`
  mismatch falls back to the public setter cast; only ModelElement-typed
  values are parent-wired, with the traversal-attribute cache shared.
- **Reference overlay**: `RefsOverlay.apply_base_path` uses the compiled
  parsed writer for `base_path`.
- **Traversal micro-costs** (`ModelTraversal`): the non-ModelElement root
  guard is hoisted out of the recursive walk, traversal-attribute cache
  lookups are inlined, array-key prefix interpolation is skipped for
  empty collections, and frozen index-name strings replace per-key
  `Integer#to_s`; structural keys are unchanged (parity spec).

Parity evidence: cold vs warm `to_hash` and formatted output on the
`parser_compiled_schema_set_spec` fixtures plus a 12-schema SRL subset
(cold parse vs warm compiled-set load) equal — the cold constructor path
and the sparse warm path differ in `using_default?` marks on 17,033 of
707,425 entries, with serialization and formatting identical; overlay
restore parity against the public setter cast on all SRL overlay hashes
(1,632 `RemarkInfo`, 3,520 `RemarkItem`, 574 `InformalPropositionRule`
— 0 to_hash diffs) and the new `model_element_warm_hydration_spec`
cases; fast vs lutaml generic instantiate state (to_hash, using_default?
marks, mutation-after-parse) 0 diffs. Specs: warm hydration / compiled
set / core / lazy repository / empty parameter lists / item graph /
ractor (56 examples, 0 failures, 1 pending — the native-extension-absent
skip), and model element, model_element to_s, remark info/item, entity,
schema body order, parser, remark attacher, builder source span,
formatter round trip (108 examples, 0 failures).

Residual: the ext wire (`Set#next` Rust JSON decode + per-node Ruby
attrs hash) and the sidecar JSON parse stay as measured; the steady
warm load is now dominated by those plus GC rather than Ruby
`instantiate` or the overlay walk.

## Options considered

**A — Status quo+.** Rust keeps parse+artifact; all new semantics
(Checker catalog, mapping validation) land in Ruby. No rewrite risk,
parity harnesses stay, but the hydration floor remains and the Rust
surface stays private.

**B — Lazy binding (the recommended milestone).** Keep the Ruby model
as the canonical object model for feature work, and add a READ path
that serves metanorma directly from Rust-held compiled-set data:
expressir_core exposes accessors over the loaded set (schema by id,
kind listings, field reads), and a lutaml Drop proxies them on
demand — rendering never instantiates the full object graph.
lutaml keeps ownership of mappings/serialization/Drop
integration; the Drop becomes the literal "Expressir in Rust bound to
metanorma via lutaml".

**C — Full Rust Expressir.** Model + semantics in Rust; Ruby keeps
only Drops and CLI glue; publish expressir-rs on crates.io; unlock
non-Ruby consumers (standalone binary, WASM). Rejected for now: it
re-implements eeng-validated semantics with parity risk, doubles CI,
and metanorma still needs a Drop/FFI layer — the boundary cost moves,
it does not disappear.

**Decision: B now; C deferred behind explicit triggers**
(a non-Ruby consumer materializes; the Ruby semantic layers become a
measured bottleneck — they are not today; or crate publishing is
wanted for supply-chain reasons independent of consumers).

## Milestones

### M1 — rev-pinned core dependency (supply chain, one line)
The ext pins `expressir-rs = { git …, branch = "main" }`; a released
gem can pick up a shifted core. Pin `rev = "<sha>"` per expressir
release (2.4.8 ↔ today's expressir-rs main), bump per release.

### M2 — lazy Drops for the metanorma hot path
1. expressir-rs: read accessors over the loaded compiled set
   (`schema(id)`, kind listings, per-declaration field reads,
   remark/refs overlay application in place).
2. expressir_core: magnus wrappers returning primitives.
3. Ruby: `LazySchemaDrop` (lutaml #319 custom Drop, the same
   seam as #255/#426) implementing id / declaration listings / source
   faces via the accessors.
4. Gates: suma-style schema-doc pages render output-comparable with
   the eager path on a fixture corpus; warm page-render benchmark;
   SMRL warm-start CPU target ≤ 30 % of today's 128 s for the
   read-only path.

### M3 — semantics placement rule (standing)
New semantic features land in Ruby **unless** they are
parse-adjacent or graph-scale (then Rust in expressir-rs). The
Checker catalog (12) and mapping validation (18) stay Ruby; SHTOLO
stays Ruby with its eengine differential as the gate.

### M4 — trigger review for option C
Reassess on any of: a non-Ruby consumer request; hydrate/overlay CPU
re-emerging as the top cost after M2; a crates.io publication ask.
M2's accessors are exactly the seed of C's public API — nothing in B
is throwaway.

## What lutaml owns in every option

The mapping DSL (yaml/json faces — incl. the #88 `mapping.yaml`
reader), Liquid integration (#319 Drops), artifact serialization —
the binding contract between the engine and metanorma. Rust never
duplicates it.

## Residuals closed (2027-01-01, expressir#1099)

The remaining validator, MCP xref and fresh-process hydration residuals
from `TODO.max-perf/15-deep-audit-2027-01.md` were closed; the full
validator/xref scale receipts are there. Re-measured on the same
132-schema SRL corpus (153,705 post-overlay nodes, 65 hydrated classes)
with `benchmark/warm_hydration.rb` (`ITERATIONS=5`, Ruby 4.0.7, native
extension 2.5.54 bundle via `ruby -Ilib`, load average 57.39/47.50/41.48
at start rising to 63.79, process CPU seconds):

| phase (SRL 132 schemas, CPU) | fresh iteration 1 | steady median (iterations 2-5) |
| --- | --- | --- |
| `Set.open` | 0.010 | 0.008 |
| `matches_sources` | 0.022 | 0.022 |
| `Set#next` hydrate | 0.537 | 0.213 |
| `finalize_loaded_file` | 0.003 | 0.002 |
| parents + overlays (fused walk) | 0.341 | 0.297 |
| repository + item graph | 0.006 | 0.002 |
| **warm load total** | **0.920** | **0.543** |
| `Parser.from_files(compiled_set:)` opaque | — | 0.518 |

Steady-state hydration/walk phases are unchanged old vs new within
loaded-box noise; `benchmark/warm_hydration.rb` now also prints the
fresh-minus-steady delta that isolates the fresh-process fixed cost.

Expressir-side fixed-cost reductions (no wire/JSON change):

- Removed 73 duplicate `attribute :_class` declarations (inherited from
  `ModelElement`) and `Identifier`'s duplicate `untagged_remarks`
  (inherited from `ModelElement`). Model-class preload: 359 -> 263
  declared attributes, 528 -> 432 lutaml `publish_ractor_metadata!`
  calls, preload median 0.272 s -> 0.240 s (-12%; medians of 5
  interleaved fresh processes); `attribute` 0.113 -> 0.080 s,
  `publish_ractor_metadata!` 0.118 -> 0.092 s.
- Compiled each class's wire hydrator and `self.instantiate` in one
  `class_eval` and skipped lutaml's raw-state-reader recompile when all
  raw readers already exist (65 classes): per-class plan build
  0.0184 -> 0.0150 s; `compile_wire_hydrator` 0.0131 -> 0.0100 s.
- Fresh-process single `Parser.from_files(compiled_set:)`:
  median 0.818 s -> 0.778 s (-0.041 s, -5.0%; 15 interleaved
  alternating fresh processes, load average ~37). First-minus-steady
  hydrate delta in the 5-iteration pair above: 0.380 s -> 0.313 s.

Remaining fixed cost is upstream in lutaml 0.12.82: every
`attribute`/`key_value` declaration calls `publish_ractor_metadata!`,
which re-runs `ractor_mappings_snapshot` (`Marshal.dump` per format) and
`Lutaml::Context.publish` (`shareable_copy`) — ~0.09 s median on a
model preload. It is not removable expressir-side without patching or
changing the gem; proposed upstream fix is to publish once per class (or
on a metadata/mapping fingerprint change) rather than per declaration.

Parity: `to_hash` JSON digests identical old vs new on 28 fixture files
(core lane, Ruby lane, `from_hash` round trips) and on the full
132-schema warm load (`6c7a3d4c3b541ef11bdb285fa6514ec2a1fa2cfafb8c024d56f7c6b20b70a66c`).
Scoreboard baseline re-measured in `TODO.compat/03-scoreboard.md`.
