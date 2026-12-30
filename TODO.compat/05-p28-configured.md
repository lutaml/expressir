# 05-p28-configured — P28 configured binding (ISO 10303-28 clauses 8/10) — the TODO.p28/05 promotion

 configuration directives over the default binding. Acceptance: the clause 8/10 fixture corpus reads and writes with round-trip parity; clause-cited rules.

## Status: done

- `Expressir::P28::Configuration`
  (`lib/expressir/p28/configuration.rb`): parses and validates the
  full clause 10 configuration language (annex D `configuration.xsd`
  shape, namespace `urn:iso10303-28:ex`) — options, type/entity/
  attribute/inverse/aggregate scopes, schema/uosElement/uosEntity/
  rootEntity elements, includes, select patterns (10.2.26) and the
  clause 10.2 precedence.
- Applied over the clause 7 default derivation
  (`P28::Xsd.format(schema, configuration:)`): target namespace
  (7.7.2 via clause 8), naming convention (7.1.2/10.2.14: initial-upper
  default, camel-case, preserve-case, `xml` -> `x-m-l`), explicit
  type/entity/attribute renames, map (8.3.6), keep, use, notation,
  facet, schema options, uosElement naming, and the clause 8.6
  accessor representations.
- Configured instance faces (`Expressir::P28::ConfiguredUos`, through
  `P28::Uos.emit`/`parse(..., configuration:)`): the clause 9
  encodings under the clause 10 directives (exp-attribute, content/
  use-id/exp-type, tagless, map, keep), with the clause 8/10 fixture
  corpus in `spec/fixtures/p28/` round-tripping value-identically.
- Envelope (`P28::Document`): configuration elements embedded by
  value (9.2.4), the uos `configuration` attribute linked/resolved
  (9.2.6.1), includes resolved across sibling configuration elements.
- CLI: `expressir p28 xsd|emit|parse ... [--configuration FILE]`.
- Default invariant (acceptance): a configuration with no directive
  deviating from the defaults derives and emits byte-identically to the
  unconfigured default binding, so the TODO.p28/01-04 corpus stays
  unchanged. Pinned in `spec/expressir/p28/configuration_spec.rb`,
  `configured_uos_spec.rb`, `xsd_configured_spec.rb`,
  `document_spec.rb`, and `spec/expressir/commands/p28_spec.rb`.
- Directives outside the applied subset are parsed and preserved
  without effect, registered as divergence D-04 in
  `docs/_guides/compat/interchange.adoc` (clause-cited).
