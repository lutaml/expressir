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
