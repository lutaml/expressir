# 05 — configured binding (ISO 10303-28 clauses 8 + 10)

The configuration-directive layer over the clause 7 default binding:
the clause 10 configuration language parsed, validated and resolved,
and the clause 8 configured XML Schema binding plus clause 9 instance
encodings driven by the applicable directives.
Source: `/Users/mulgogi/src/mn/iso-10303-detached-docs/sources/iso-10303-28/`
(clause 10 `sections/10-configuration.adoc`, clause 8
`sections/08-configured.adoc`, clause 9 encodings).

## Clause 10 configuration language

`Expressir::P28::Configuration.parse` reads a standalone
`<configuration>` element (namespace `urn:iso10303-28:ex`) or an
`iso_10303_28` envelope holding one or more configuration elements
(`parse_envelope`, `parse(..., id:)`). The full scoping-element set is
parsed and validated:

- `configuration` attributes: `id` (required), `schema`,
  `targetNamespace`, `configuration-location` (by-reference element
  must be empty).
- `include` (10.1): resolves against sibling configurations in the
  same envelope; cycles, unknown ids and by-reference includes are
  errors.
- `option` (10.3.1): `inheritance`, `exp-type`, `entity-attribute`,
  `concrete-attribute`, `tagless`, `naming-convention`, `keep-all`,
  `generate-keys`; multiple option elements merge, duplicate
  attributes are errors.
- `type`, `entity`, `attribute`, `inverse`, `aggregate` (10.3.2-10.3.6)
  with every directive attribute and enum/boolean/non-negative-integer
  validation; `entity` requires exactly one of `select`/`synthetic`;
  `inverse` exactly one of `select`/`invert`; `attribute` requires
  `select` unless `new="true"`.
- `schema` (10.3.7): target namespace, form defaults, object types,
  schema version, embed-schema-items, and the
  `namespace`/`include`/`containerObject`/`additionalObject` children
  (one schema element per configuration).
- `uosElement`, `uosEntity`, `rootEntity` (10.3.8-10.3.10) with
  `addAttribute` children.
- Select patterns (10.2.26/Table 9): identifier lists, `?`, `#`, `@`,
  `!`, `*`, `+`, `^`/`⋀`, case-insensitive unless
  `naming-convention="preserve-case"`.
- Precedence (10.2): attribute > type > entity > option, with the
  entity `exp-attribute="attribute-tag"` exception for entity-typed
  attributes (10.5.1.3); conflicts at the same level are resolved by
  last matching directive in document order (the standard leaves them
  undefined), includes expand before their including file.
- A configuration with only default-valued directives is the default
  binding (clause 8 preamble): `configured?` is false and the default
  derivation/emission is byte-identical.

## Applied configured binding

`Expressir::P28::Uos.emit`/`parse` accept `configuration:` and
`Expressir::P28::Xsd.format` consumes the same configuration:

- `naming-convention` and `name` renames (10.2.1/10.2.14/8.1.2),
  including the `xml*` -> `x-m-l*` XML-name rule, applied through
  entity/type/attribute references;
- `targetNamespace` and the `schema` directive options: form defaults,
  `version`, `embed-schema-items` (inline Base XML Schema),
  `uosElement/@name` (8.8);
- `map` (10.2.13/8.3.6): named-type restriction base, primitive
  accessor type, `xs:base64Binary` binary encoding, wrapper element
  names; validation against the fundamental type;
- `keep="false"` (10.2.11): omitted entities, types, attributes,
  XSD accessors and instance attributes;
- `exp-attribute` (10.2.5/8.6/9.4): `attribute-content` (accessor
  attributes, entity IDREF, list-of-values aggregates),
  `attribute-tag` (accessor elements, by-reference `ref` + `xsi:nil`,
  by-value content), `double-tag` (default for entity attributes,
  nested instance elements, `content="value"`/`"ref"`),
  `type-tag` for entity-valued attributes (instance element replaces
  the accessor), `no-tag-simple` (`simpleContent` + accessor
  attributes, text-node instance value);
- `content` (value/ref) and `use-id` (10.2.3/10.2.10/9.4.1) with
  `exp-type` root/value (10.2.2): by-value nested instances (with the
  id only under `use-id="true"`, 9.3.1) versus independent instances;
- `tagless` (10.2.8/9.8): `true` -> LIST of values / IDREFS; `false`
  -> sequence of instance elements (`exp:*-wrapper`, defined-type
  wrappers, entity instance elements); defaults true for simple/enum
  bases and false for strings/binary/entities;
- `use` (10.2.20): accessor `minOccurs`/`minOccurs=0` cardinality;
- `notation` (10.2.16/8.3.1.3/8.6.4.1): `xml:notation` extension;
- `facet` (10.2.22): complexType attributes (`abstract=true`);
- `iso_10303_28` document envelope (9.2.4/9.2.6.1): configuration
  elements embedded by value, uos `configuration` attribute linked by
  schema id, parsing applies the referenced configuration (and
  resolves the schema from it when the uos omits `schema`).

The clause 8/10 fixture corpus lives in `spec/fixtures/p28/`
(`configured_demo.*`, `translation_demo.*` — the clause 10.3.4
no-tag-simple example shape).

## Residual (D-04)

Parsed and validated but preserved without effect, registered as
divergence D-04 in `docs/_guides/compat/interchange.adoc`: `no-tag`,
`inverse`, `synthetic`/`new` entity types, `tag-source`/`tag-values`,
nested-aggregate `flatten`/`aggregate-content` (nested aggregates are
outside the v1 configured surface), `aggregate` element configuration,
`implementation`, `ref`, `generate-keys` key/keyref constraints,
`inheritance` mapping derivation, `type-tag` on non-entity data types,
`double-tag` on aggregates, `content="ref"` on non-entity values,
`attribute-content` on sequence-of-elements aggregates,
`map="xs:year"` encoding, schema `namespace` aliases, schema
`include`, `containerObject`, `additionalObject`, `uosEntity`,
`rootEntity`, `defaultObjectType`/`defaultRootObjectType`.

## Acceptance

- The clause 8/10 fixture corpus reads and writes with round-trip
  parity (value-identical populations).
- Configuration directives parse, validate and resolve per clause 10.
- Default binding writer/reader and XSD specs stay byte-identical for
  inactive configurations.

## Status: done (#1006)

- `Expressir::P28::Configuration`
  (`lib/expressir/p28/configuration.rb`): full clause 10 parse,
  validation, includes, select patterns, directive precedence and
  effective-directive queries.
- `Expressir::P28::TypeInfo` (`lib/expressir/p28/type_info.rb`):
  defined-type/aggregate/fundamental resolution and instance-element
  wrapper names shared by the configured faces.
- `Expressir::P28::ConfiguredUos` (`lib/expressir/p28/configured_uos.rb`):
  configured clause 9 writer/reader; `P28::Uos.emit`/`parse` dispatch
  to it when `configuration.configured?` and keep the native/default
  path otherwise.
- `Expressir::P28::Xsd.format` configured derivation (clause 8
  directives above); `Expressir::P28::Document` embeds and resolves
  configuration elements (9.2.4/9.2.6.1).
- CLI: `expressir p28 xsd|emit|parse SCHEMA ... [--configuration FILE]`
  (`lib/expressir/commands/p28.rb`, registered in `lib/expressir/cli.rb`).
- Specs: `spec/expressir/p28/configuration_spec.rb`,
  `configured_uos_spec.rb`, `xsd_configured_spec.rb`,
  `document_spec.rb`, `spec/expressir/commands/p28_spec.rb`.
- Docs: `docs/_pages/p28.adoc`, `docs/_guides/compat/interchange.adoc`
  (D-04), `docs/_guides/compat/toolchain.adoc`, `README.adoc`.
