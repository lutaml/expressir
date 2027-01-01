# TODO.max-perf/15 — Deep performance audit + quick wins (2027-01-01)

Audit of `2.5.51` (main `e1ec3865`) on the shared arm64-darwin box (load
average 118-320 during measurement), Ruby 4.0.7, `expressir_core`
v2.5.34 (installed 2.5.49 platform bundle mapped into the worktree load
path). All numbers are process CPU seconds (`CLOCK_PROCESS_CPUTIME_ID`).
Fixtures: a generated 85 KB 600-entity schema (the scoreboard
`scoreboard_large` fixture, "gen"), `geometric_model_schema.exp`
(28 KB, "srl"), `geometric_model_schema_annotated.exp` (190 KB, "ann"),
and the existing 132-schema SRL compiled set (warm hydration).

## Landed changes (the `perf/deep-audit-2027` PR)

### 1. Position indexing no longer formats every node

`ModelElement#source` renders the node's subtree through the formatter
(hyperlink pass included). `NodePositionIndex#collect_nodes` probed
`node.source` for every node, `position_valid?` formatted the root
`Schema`/`ExpFile` at byte 0, and `RemarkAttacher.extend_source_slices`
formatted every node again (to refresh the hydrate-only `source`
attribute, whose reader always formats and which nothing reads).

- `collect_nodes` uses the captured `source_length` when present (every
  positioned node in both the wire and builder lanes carries it: audited
  0 positioned nodes without length and 0 nil-source nodes over gen, ann,
  srl and 67 spec fixture files) and probes `source` only as the
  span-length fallback.
- `position_valid?` accepts a byte-0 `Schema` or non-empty `ExpFile`
  without formatting (the only zero-offset nodes observed in the audit;
  old and new index entry signatures are equal: 3002 entries on gen, 547
  on ann).
- `extend_source_slices` keeps the `source_length` growth and stale
  `@formatted_source` memo drop without formatting.

| phase (CPU seconds) | before | after |
|---|---|---|
| `NodePositionIndex.new` gen (85 KB) | 0.152 (0.286 in the same-process format-check A/B) | 0.011 |
| `RemarkAttacher.extend_source_slices` gen | 0.213 | 0.017 |
| `RemarkAttacher.extend_source_slices` ann | 0.049 | 0.003 |
| `RemarkAttacher.extend_source_slices` srl | 0.049 | 0.003 |
| `RemarkAttacher#attach` (Ruby lane) gen | 0.237 | 0.035 |
| `Lsp::Document.new` cold open gen | 0.431 | 0.200 |
| `Lsp::Document.new` cold open ann | 0.150 | 0.102 |
| `Lsp::Document#update` warm incremental gen | 0.317 | 0.077 |

### 2. `ModelVisitor` traverses only child-bearing attributes

`ModelVisitor#visit` iterated `node.class.attributes.each_key` (dispatching
every scalar reader per node); it now uses the cached
`ModelElement.traversal_attributes` list the structural walkers use.
Old vs new traversal sequences are identical (7802 nodes gen, 2309 ann).

| phase (CPU seconds) | before | after |
|---|---|---|
| `ResolveReferencesModelVisitor` gen | 0.0360 | 0.0228 |
| `ResolveReferencesModelVisitor` ann | 0.0149 | 0.0070 |
| `Document::Collector` (`Document#all_nodes`) gen | 0.0285 | 0.0093 |
| `Document::Collector` ann | 0.0078 | 0.0034 |

### 3. LSP document symbols cached; rename paths skip needless model parses

- `Document#symbols` memoizes its rows per document version (reset in
  `parse!`), and `Document.new(..., parse: false)` builds a text-only
  document for position/range math.
- `Workspace#apply_edits` uses the text-only document for its scratch
  position translator; MCP `lsp_rename_edits` (symbol_path) uses it for
  range conversion and validates the edited text with the native
  `Core.lsp_symbols` parse instead of `Parser.from_exp`.

| measurement (CPU seconds) | before | after |
|---|---|---|
| `document.symbols` #1 gen | 0.230 | 0.039 |
| `document.symbols` #2 gen (same document) | 0.028 | 0.000 |
| `document.symbols` #1 ann | 0.043 | 0.006 |
| `workspace_symbols` 2 open gen documents, #1 | 0.458 | 0.091 |
| `workspace_symbols` 2 open gen documents, #2 | 0.054 | 0.002 |
| MCP `lsp_symbols` gen | 0.705 | 0.238 |
| MCP `lsp_rename_edits` symbol_path gen | 2.636 | 0.336 |
| `Workspace#rename` gen | 1.986 (post-#1/#2; pre-audit higher) | 1.400 |

Scoreboard (`Expressir::Scoreboard.run`, reps 3, warmup 1, load ~118-190
at measure time; committed baseline in parentheses):

| row | before (baseline) | after |
|---|---|---|
| parse (native) | 0.001028 | 0.000953 |
| parse (ruby) | 0.004777 | 0.008110 |
| compare | 0.009361 | 0.009355 |
| validate | 0.004605 | 0.003371 |
| flatten | 0.002848 | 0.002331 |
| lsp cold open | 0.434668 | 0.225791 |
| lsp edit | 0.342151 | 0.081085 |
| warm hydrate | 0.090609 | 0.096288 |

The parse (ruby) and warm hydrate rows are within loaded-box noise for
these small fixtures; the LSP rows move with the changes above.

Specs: new `spec/expressir/express/model_visitor_spec.rb`; added examples
in `spec/expressir/express/node_position_index_spec.rb` (index build does
not format nodes), `spec/expressir/lsp/document_spec.rb` (symbols cache
survives repeated calls and refreshes on edit), and
`spec/expressir/mcp/tool_registry_spec.rb` (rename producing invalid
EXPRESS rejected). Targeted run: 89 examples, 0 failures (plus the three
re-run spec files after the RuboCop cleanup).

## Audit findings filed as issues

- #1058 LSP native symbols/rename delegation dead
  (`Expressir::Core::NATIVE_AVAILABLE` is not defined; the #646 delegation
  spec currently compares the Ruby lane against itself).
- #1059 Ruby checker walk is quadratic on WHERE rules; ValidationReceipt
  forces it (ann: `use_core: false` 1.142 s vs core 0.137 s, 286 notes
  identical; synthetic 20/40/80 entities: 0.034/0.129/0.429 s vs core
  0.032/0.029/0.055 s; gen 600 entities >7 s).
- #1060 `Parser.from_exp` / source-mode MCP tools ride the Ruby builder
  lane (gen 1.979 s vs native attached 0.153 s; ann 0.665 s vs 0.097 s).
- #1061 `LineWrapper` is quadratic on multibyte lines (ASCII 1000/2000:
  0.0014/0.0027 s; "é " 1000/2000/4000: 0.0057/0.0209/0.0743 s).
- #1062 LSP rename verification costs: 3 full Document parses before
  this PR, `SchemaCompare#signature` calls `to_hash` per declaration,
  `target_at` regex-scans every declaration (`name_offset`).
- #1063 Checker core path rebuilds the repository wire via `to_hash`
  instead of reusing the retained `ExpFile#core_wire` (gen: check 0.400 s
  vs direct core-wire check 0.303 s; ann 0.137 vs 0.110; notes equal).

## Residual observations (not filed)

- Warm hydration fresh process (132-schema SRL compiled set): iteration 1
  1.238 s vs steady iteration 2 0.730 s; the difference is
  `set_next_hydrate` 0.760 s vs 0.289 s (model class autoload +
  per-class wire hydrator compilation, ~0.47 s). Steady breakdown:
  hydrate 0.289 s, fused parents+overlays walk 0.353 s, overlays JSON
  0.031 s, open/matches 0.051 s, repository/graph 0.006 s; opaque
  `from_files(compiled_set:)` 0.779 s.
- P21 validator lookups are linear in schema entities per instance
  (`find_entity`/`find_type`/`mapped_slots`; `Entity#supertype_closure`
  rescans all schemas): synthetic E=200/N=2000 validate 0.034 s, so small
  today, but O(instances x entities) at scale; no change landed.
- MCP `Xref#build_used_in` de-duplicates with `Array#include?` per
  reference (`mcp/xref.rb:116`), O(k^2) per target on the Ruby fallback
  lane.
- The native `Core.lsp_symbols` parse alone costs 0.145 s on the 85 KB
  fixture, so the model-walk symbol path (now 0.039 s) is the better
  primary lane; see #1058 for the dead-constant decision.

## Follow-up (2027-01-01, expressir#1099): residuals closed

Receipts below were taken on the shared arm64-darwin box, Ruby 4.0.7,
with the 2.5.54 native extension bundle and `ruby -Ilib`; old (main
`6508f2ef`) and new (`fix/1099-perf-residuals`) runs alternate in fresh
processes. Process CPU seconds (`CLOCK_PROCESS_CPUTIME_ID`); the box was
under concurrent agent load (load average 27-72 during the receipts).

### 1. P21 validator schema inventory index

`Expressir::P21::SchemaIndex` (`lib/expressir/p21/schema_index.rb`) is
built once per `Validator.validate` pass and shared with `P21::Typing`:
downcased entity/type tables (first declaration wins), short-name
aliases, per-entity supertype closures resolved once against the
enclosing repository's schema inventory, mapped slots, explicit/derived
attribute caches, enumeration item/name tables, and subtype constraints
grouped by `applies_to`. Public
`Validator.find_entity/find_type/mapped_slots/enumeration_items` keep
their signatures and results; the index is a snapshot, and validation
builds a fresh one per call, so schema mutations stay visible.

Parity: snapshots of notes, mapped slots, typing results and lookups on
the `spec/fixtures/p21` schemas plus a synthetic schema (multi-level
inheritance, derived redeclaration, enum/named-type/select/domain rule,
complex records, ONEOF subtype constraint, short names, schema mutation
add/remove/attribute edits) are identical old vs new; new
`spec/expressir/p21/schema_index_spec.rb`.

`benchmark/validator_scale.rb` (synthetic binary-tree hierarchy of E
entities, T=32 enum types, N instances including complex and invalid
rows; findings digest `notes=3` and typing digest equal old/new):

| workload | validate before | validate after | typing before | typing after |
| --- | --- | --- | --- | --- |
| E=200, N=2000 | 0.3011 s | 0.0726 s (4.1x) | 0.0895 s | 0.0072 s (12.4x) |
| E=400, N=4000 | 1.0231 s | 0.1543 s (6.6x) | 0.3105 s | 0.0173 s (18.0x) |

### 2. MCP xref used-in accumulation

`Xref#build_used_in` collapses each instance's references with one
`Array#uniq` hash pass (the old path ran `Array#include?` per reference,
O(references x instances) on the Ruby fallback lane). Output bytes and
`refs:` lines are unchanged.

`benchmark/xref_used_in.rb` (each instance repeats 5 refs to two shared
targets; report digest equal old/new):

| instances | report before | report after |
| --- | --- | --- |
| 2000 | 0.2056 s | 0.0192 s (10.7x) |
| 3000 | 0.4515 s | 0.0259 s (17.4x) |

### 3. Fresh-process warm hydration fixed cost

Expressir-side changes (no wire/JSON change):

- `attribute :_class` duplicate declarations removed from 73 model
  subclasses (inherited from `ModelElement` with the same default and
  mapping); `Identifier` no longer re-declares `untagged_remarks`
  (already inherited from `ModelElement`).
- The compiled wire hydrator compiles its instance method and
  `self.instantiate` in one `class_eval`, and skips lutaml's
  `sparse_state_defaults_name!` raw-state-reader recompile when every
  declared attribute already carries its `__lutaml_raw_*` reader
  (65 classes in the SRL load).

Model-class preload (5 interleaved fresh processes): declared
`attribute` calls 359 -> 263, lutaml `publish_ractor_metadata!` calls
528 -> 432; preload median 0.272 s -> 0.240 s (-12%); inside it
`attribute` 0.113 s -> 0.080 s and `publish_ractor_metadata!`
0.118 s -> 0.092 s. Per-class hydrator plan build (5 interleaved):
0.0184 s -> 0.0150 s; `compile_wire_hydrator` 0.0131 s -> 0.0100 s;
`compile_wire_instantiate` 0.0027 s -> folded into the same eval.

Fresh-process single `Parser.from_files(compiled_set:)` over the
132-schema SRL set (15 interleaved alternating fresh processes, load
average ~37): median 0.818 s -> 0.778 s (-0.041 s, -5.0%). In
`benchmark/warm_hydration.rb` the first-minus-steady hydrate fixed
delta went 0.311 s -> 0.253 s in an earlier load-32 A/B pair, and
0.380 s -> 0.313 s in a load-45-64 5-iteration pair; steady-state
hydration and walk phases are unchanged within loaded-box noise (the
steady stage split is re-baselined in
`TODO.parity-ee/19-architecture.md`).

Remaining fixed cost is upstream in lutaml 0.12.82:
`Serialize::AttributeDefinition#attribute` and `#key_value` call
`publish_ractor_metadata!` on every declaration, which re-marshals the
inherited mappings (`ractor_mappings_snapshot` -> `Marshal.dump` per
format) and deep-copies the metadata payload (`Lutaml::Context.publish`
-> `shareable_copy`). That ~0.09 s `publish_ractor_metadata!` median
cannot be removed expressir-side without patching or changing lutaml;
proposed upstream fix: publish once per class (or when an attribute/
mapping fingerprint changes) instead of on every declaration. No
gemspec or floor change.

Parity: `to_hash` JSON digests identical old vs new on 28 fixture files
(native core lane, pure Ruby lane, and `from_hash` round trips), and on
the full 132-schema SRL warm load (132 schemas, 153,705 nodes, 65
hydrated classes; digest
`6c7a3d4c3b541ef11bdb285fa6514ec2a1fa2cfafb8c024d56f7c6b20b70a66c`).
