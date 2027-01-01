# TODO.sota — the SOTA program (vision)

Expressir is the open compiler-infrastructure layer for ISO 10303
information models: a faithful, programmable model of EXPRESS
(ISO 10303-11), the standard transformations between the language's
normative forms (Annex G longform, Part 21, Part 28/XML, XSD, MIM
mappings), and CI-grade guarantees for the standards corpus. The
eengine-parity program (TODO.eengine, done) made it the ecosystem's
reference toolchain. This program takes it to SOTA — the point where
Expressir is not just the ecosystem's parser but its *engine*, its
developer platform, and its interoperability hub.

## Execution order and status

| n | task | tier | status |
|---|------|------|--------|
| 01 | static type checking of expressions | semantics | done (tiers 1-6; :check_expr_operand_domain/:check_expr_initializer_type/:check_expr_assignment_type/:check_expr_return/:check_expr_where_boolean/:check_expr_unique_duplicate; corpus 261-slice 0 notes) |
| 02 | evaluator — run EXPRESS (functions, WHERE rules over populations) | execution | done (value model + ch.12 expressions, ch.13 interpreter, clause 14/15/16 built-in audit complete #1005 (FORMAT, VALUE_UNIQUE, INSERT/REMOVE, ROLESOF/USEDIN roles; 38 standard built-ins), instance-aware eval over P21 populations, Rules.check with SELF; eengine validate broken — mutation-sweep differential) |
| 03 | conformance (Part 21 conformance corpus, property-based grammar harness, G.1.7 closure) | rigor | done (P21 annex corpus + negative ladder-exclusion gate; generated round-trip harness + nightly corpus tier + rake conformance; every Annex G rule audited) |
| 04 | LSP + incremental platform | platform | done (stdio LSP 3.17 server + `expressir-lsp` binary; Checker diagnostics with push + pull reports; USE/alias definition, references, hover; cross-schema rename verified by SchemaCompare+Formatter; native direct-model parse lane (`Core.parse_to_model_attached`) replacing the slower incremental-session wire hydration, fixed in #1002; full LSP 3.17 surface — code actions/resolve, code lenses, inlay hints, document links, signature help, selection ranges, declaration/typeDefinition/implementation, call hierarchy, range/on-type formatting, workspace file events and configuration — in #1004; LSP latency receipts recorded in #981 and re-measured in #1002; #1030 adds the incremental attached-model edit fast lane (`IncrementalSession#attached`/`#apply_edit_attached`, LSP document session with single-span edits and full-parse fallback) |
| 05 | interop exports (JSON Schema, OWL/RDF) | interop | done (JSON Schema 2020-12 + OWL/Turtle exporters, CLI commands, decision guides; Annex H population consumer round-trip; SRL corpus tier; UML/XMI optional not shipped) |
| 06 | dialect awareness (1994 vs 2004, amendments) | semantics | done (Dialect normalize + parser/checker flag; :check_dialect_2004_only/:check_dialect_deprecated/:check_dialect_mixed; audited 2004 change list fixture with live examples; both-dialect corpus tier; edition migration transforms #1100 (DialectMigration, `expressir migrate`, MCP `migrate`, Annex G folding + SUBTYPE_CONSTRAINT rewrite)) |
| 07 | reference artifacts (grammar cross-walk, published guides) | reference | done (250-rule generated cross-walk with divergence classes + sync spec; trended nightly metrics artifact; checker/p21/shtolo/evaluator/lsp guides with generated note-id catalog) |
| 08 | MCP server (`expressir mcp`) | platform | done (stdio JSON-RPC 2.0 MCP server, 23 tools over the full engine with native/Ruby lanes, guide + README + specs; TODO.sota/08-mcp.md) |

Dependency shape: 02 consumes 01's type tiers loosely (interleave by
tier when a check needs execution semantics). 04 scaffolds
independently; its diagnostics richness grows with 01. 03/05/06/07 are
independent.

## Sources

- ISO 10303-11 text: `~/src/mn/iso-10303-11/sources/sections/`
  (expressions ch.12, statements ch.13, data types ch.8, rules 9.x,
  Annex A/B productions).
- Part 21: `~/src/mn/iso-10303-detached-docs/sources/iso-10303-21/`.
- stepmod corpus: `~/src/mn/iso-10303-stepmod/data/` (SRL/BOM/module
  manifests; the 265-file <250KB resource slice is the fast
  differential set).
- eengine oracle: `~/bin/eengine` — schema ops need
  `-MODE RESOURCE -STEPMOD ~/src/mn/iso-10303-stepmod`;
  --validate/--xref are broken on bare p11 (never build on them).
- leptris runs FFI-fallback on this box; no spec may assume the native
  engine.

## Standing rules

- Where eengine and ISO 10303-11 disagree, the standard wins; classify
  the divergence in the differential output, never copy silently.
- Every ported check keeps its eengine note id (where one exists) and
  cites its ISO 10303-11 clause.
- Semantics land in Ruby; parse-adjacent and graph-scale hot paths may
  land in expressir-rs (gated per task).
- All model (de)serialization goes through lutaml mappings —
  never hand-rolled to_h/from_h.
- Specs use real model instances, never doubles; rubocop clean is a
  merge gate; the suite runs in chunks on this box (full single-process
  runs OOM).
