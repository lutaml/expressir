# 05 — Interop exports: EXPRESS as a source

Expressir as the interchange point between EXPRESS and the rest of the
modeling world. These mappings are contributions (no ISO mapping
exists) — every decision is documented in the output module's docs.

## Parts (each ships)

1. JSON Schema export: entities → object schemas (attribute order,
   OPTIONAL → nullable, aggregates → arrays with bounds where
   expressible, SELECT → anyOf, ENUM → enum). Subtype handling: the
   closure flattened into allOf groups. Documented decisions file.
2. OWL/RDF export: the ifcOWL lineage generalized to arbitrary
   EXPRESS — entities → classes, supertype closure → subclass axes,
   attributes → properties with domain/range from the model, SELECT
   → union semantics, WHERE rules NOT exported (documented scope
   limit). Cite ifcOWL/EXPRESS→OWL literature in the decisions file.
3. UML/XMI export (XMI 2.5.1 / UML 2.5.1).
4. EXPRESS-G SVG renderer over the DIM model (expressir#1007).

## Acceptance

- Export the SRL corpus; a consumer round-trip (validate exported
  JSON Schema against a Part 21-derived JSON serialization of the
  Annex H population).

## Status: done

- Part 1 (JSON Schema): `Expressir::Interop::JsonSchema` renders a
  schema as JSON Schema 2020-12 — entities as object definitions
  composed with `allOf` over `SUBTYPE OF` parents, explicit attributes
  in declaration order, OPTIONAL attributes nullable and out of
  `required`, aggregates as arrays with declared bounds, SELECT as
  `anyOf` (BASED_ON folded), ENUMERATION as a string enum (BASED_ON
  folded), defined types through to their underlying primitive.
  Derived/inverse attributes, WHERE/UNIQUE rules and constants are
  documented exclusions. CLI: `expressir export-json-schema`.
  Decisions: `docs/_guides/interop/json-schema.adoc`.
- Part 2 (OWL/RDF): `Expressir::Interop::Owl` renders Turtle — entities
  as `owl:Class` with `rdfs:subClassOf` per supertype, explicit
  attributes as object/datatype properties with domain and range,
  SELECT as an `owl:unionOf` equivalent class, ENUMERATION items as
  individuals, primitive defined types as `rdfs:Datatype` with XSD
  equivalences; aggregates range over `rdf:List`. SUPERTYPE OF and
  SUBTYPE_CONSTRAINT expressions map to OWL 2 class axioms
  (`owl:disjointUnionOf` / union, intersection and complement
  expressions), DERIVED/INVERSE attributes carry markers and property
  characteristics (`owl:FunctionalProperty`, `owl:inverseOf` /
  inverse property expressions, `owl:InverseFunctionalProperty`),
  WHERE/UNIQUE and global Rule nodes are deterministic `express:`
  annotation links (`owl:hasKey` for UNIQUE), and aggregate bounds are
  `express:` annotations (see #1089). WHERE rule bodies remain a
  documented expressivity limit. CLI: `expressir export-owl`. Decisions
  and the ifcOWL lineage citations: `docs/_guides/interop/owl-rdf.adoc`.
- Part 3 (UML/XMI): `Expressir::Interop::UmlXmi` renders XMI 2.5.1
  (UML 2.5.1 namespace) — entities as `uml:Class` (ABSTRACT →
  `isAbstract`), `SUBTYPE OF` as `uml:Generalization`, explicit
  attributes as `uml:Property` with a type IDREF and lower/upper
  multiplicity (OPTIONAL → 0..1, aggregates with declared bounds,
  `*` unbounded, order/unique flags), DERIVE/INVERSE as derived
  properties, ENUMERATION as `uml:Enumeration` with owned literals,
  SELECT as a `uml:DataType` with a member comment and a
  `uml:Dependency` per resolved member, built-ins as `uml:PrimitiveType`
  elements, defined types as `uml:DataType` generalizing their
  underlying classifier. WHERE/UNIQUE rules, derived expressions and
  cross-schema references are documented exclusions. CLI:
  `expressir export-uml-xmi`. Decisions:
  `docs/_guides/interop/uml-xmi.adoc`.
- EXPRESS-G SVG (expressir#1007): `Expressir::Interop::ExpressgSvg`
  turns a DIM 0.1 document (from `Expressir::Express::ExpressgExporter`,
  which now emits ENUMERATION nodes alongside entities and SELECT
  types) into a standalone SVG built with moxml — boxes with
  title/stereotype/member blocks, OPTIONAL `?` and DERIVE/INVERSE
  member styling, generalization/association/reference/dependency
  edges with EXPRESS-G markers, deterministic layered layout
  (supertypes above subtypes, document order per layer) honouring
  explicit DIM positions when present. CLI:
  `expressir export-expressg-svg`. Decisions:
  `docs/_guides/interop/express-g-svg.adoc`.
- Corpus smoke tests for both new exporters are gated behind
  `EXPRESSIR_CONFORMANCE`, matching the JSON Schema tier.
- Acceptance: the Annex H population is serialized to JSON in Part 21
  slot order (supertype attributes first, `$`/`*` null, references
  expanded with a cycle guard) and validated against the exported
  entity definitions with an independent consumer validator in
  `spec/expressir/interop/json_schema_spec.rb` — 13 instances, zero
  errors; dropping a required attribute fails. A gated
  `EXPRESSIR_CONFORMANCE` tier exports every schema in the stepmod
  resource slice (<250 KB; >200 schemas).
