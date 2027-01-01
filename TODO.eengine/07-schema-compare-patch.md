# 07 — Schema compare & patch

TODO.parity-ee 16. Structural diff of two schemata with a
machine-applicable patch: declarations matched by canonical path
(`schema.item`); deltas added/removed/changed (per-attribute
structural diff: types, optionality, aggregates); patch output
declarable against the flattened base (eeng `--compare`/`--patch`
semantics, plugin/p11 compare entry).

## Status: done

- `Expressir::Express::SchemaCompare` — deltas at `schema.item` and
  entity-attribute `schema.item.attribute` paths; signatures are
  lutaml `to_hash` trees stripped of resolution artifacts
  (`base_path`, `ref`, `source`, remarks).
- `Expressir::Express::SchemaPatch.apply` — rebuilds the revised
  schema through the framework round trip; the base is never mutated;
  item-level `:changed` nodes subsume their attribute sub-deltas.
  The SchemaCompare delta/patch-rebuild path is interface-free: its
  patch target is a flattened (longform) schema.
- `Expressir::Express::PatchSchema` (eengine `--patch`) applies DELETE /
  RENAME / replace-or-add; a RENAME carries its references through the
  model (`PatchReferenceRewriter`, issue #1079): types, aggregates,
  SELECT members, supertypes, subtype constraints, expressions and
  RULE FOR lists, with scoped shadowing semantics and USE/REFERENCE
  imports that preserve local aliases.
- Oracle: `spec/expressir/express/schema_compare_oracle_spec.rb`
  agrees with `eengine --compare -MODE RESOURCE -STEPMOD <checkout>`
  on added/removed entities, removed attributes and enum-value type
  changes; gated on binary + stepmod checkout presence
  (EENGINE_BIN / STEPMOD_DIR). The recorded `rename-references`
  patch golden (`spec/expressir/oracle/eengine_differential_spec.rb`)
  holds the patched model inventory to eengine 5.1.0 without a binary.
