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
