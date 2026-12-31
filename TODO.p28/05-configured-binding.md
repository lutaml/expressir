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
  resolves the schema from it when the uos omits `schema`);
- `no-tag` (10.5.1.5/8.6.6/9.4.6): the associated entity's accessors
  are inlined into the owning entity element and complexType; a
  polymorphic value is an error (10.2.5) and OPTIONAL falls back to
  the default representation;
- `tag-source`/`tag-values` (10.2.17/8.5.11/9.3.1.2): the instance
  element is named from the tag-value and the tag-source attribute is
  omitted; dynamic subtype elements are declared in the schema;
- `type-tag` on named non-entity data types (10.5.1.2/8.6.5/9.4.5):
  defined-type instance elements (`*-wrapper`) and aggregates of named
  data types; defined type instance element declarations are derived
  per 7.4.3/8.4.3;
- `double-tag` on aggregates (8.6.4.3/9.4.4): accessor wrapping the
  aggregate value's instance element (defined aggregate type or
  anonymous `Seq-*`);
- `content="ref"` on non-entity values (9.4.1/9.4.3.1/9.10.2):
  independent by-value instance elements referenced by `ref`; the
  `attribute-content` form carries the id in the accessor attribute;
- `attribute-content` on sequence-of-elements aggregates (8.6.3/
  9.4.2): an independent aggregate instance element id in the accessor
  attribute, `xs:IDREF` in the schema;
- nested aggregates (8.2.2.4/9.8.5): `flatten="false"` sequence of
  rows, default `flatten="true"` serialized array with `arraySize`;
  `aggregate-content` (10.2.4), `aggregate` element `name`, `content`,
  `tagless`, `use-id` and `flatten` (10.3.6);
- `synthetic` entity types (10.3.3.1/8.5.4.5): complexType over the
  union of accessors and the synthetic instance element; `new="true"`
  entity types (10.3.3.2): a new complexType and instance element
  without replacing the base entity;
- `inverse` (10.3.5/8.6.2/9.3.1.3): kept declared INVERSE attributes
  (select/keep/keep-all), `invert` creates a new explicit attribute on
  the associated entity with minOccurs/maxOccurs, and the inverted
  explicit attribute is by-reference only and honours the inverse
  `keep`;
- `implementation` (10.2.21) and `ref` (10.2.19): verbatim XML Schema
  type definitions and `xs:attribute`/`xs:element` refs;
- `inheritance="true"` (10.2.15/8.5.4): single-supertype extension
  chains with `xs:sequence`, supertype substitution groups and
  redeclaration-free structures; multiple supertypes and redeclarations
  fall back to the inheritance-free mapping;
- `generate-keys="true"` (10.2.23/8.4.6/8.5.9/8.6.3.1/8.6.4.4):
  entity and defined-type `xs:key` definitions, `-allKey`/
  `-subtypesKey` and accessor/instance `xs:keyref` constraints;
  `generate-keys="false"` is the default (8.4.6);
- schema/document directives (10.3.7-10.3.10/8.7): `namespace` alias
  declarations and prefix rewriting, schema `include`,
  `defaultObjectType`/`defaultRootObjectType`, `uosEntity`/`rootEntity`
  generic and root entity types with `addAttribute`, `containerObject`
  carrier replacement by name/implementation, and `additionalObject`
  abstract declarations/implementations.

The clause 8/10 fixture corpus lives in `spec/fixtures/p28/`
(`configured_demo.*`, `translation_demo.*` — the clause 10.3.4
no-tag-simple example shape).

## Residual (D-04)

The remaining residuals are registered as divergence D-04 in
`docs/_guides/compat/interchange.adoc`:

- `map="xs:year"` encoding (10.2.13.2): the directive is accepted and
  the derived XSD emits `xs:year` (8.2.1.3), but the standard defines
  no clause 9 encoding for it and `xs:year` is not an XML Schema
  built-in datatype, so the uos writer/reader keep the INTEGER lexical
  encoding (9.5.3).
- `inverse`-created attributes in uos: the new explicit attribute of
  `invert` and kept declared INVERSE attributes are derived in the
  configured XSD, but the Part 21 population model carries explicit
  attributes only (its record slots come from the EXPRESS explicit
  attribute order); inverse values are not part of the population, so
  the clause 9.3.1.3 instance encoding of those attribute values has
  no population source. The inverted explicit attribute side
  (content=`ref`, `keep`) is applied in uos.
- `new="true"` entity types in uos: the new data type exists only in
  the context schema and has no EXPRESS keyword/instance in a Part 21
  population; its XSD definition is derived.
- `implementation`/`ref` in uos: these are XML-Schema-level directives
  (10.2.19/10.2.21) whose instance representation is user-defined or
  external; XSD derivation applies them, no clause 9 encoding exists.
- `flatten="true"` over non-rectangular LIST aggregates (10.2.9):
  affected aggregate structures should be rectangular; the
  serialized-array form (9.8.5.4) carries `arraySize` only and cannot
  recover ragged row boundaries.
- `inheritance="true"` with attribute redeclarations (8.5.4.3/8.5.4.4):
  the derivation falls back to the inheritance-free mapping; restriction
  structures with redeclarations are not generated.
- `containerObject` `implementation` (10.3.7.3): the implementation
  value is inserted verbatim as the replacement complexType and the
  context uos complexType extends it, adding the root-element choice;
  the standard's "except for the enumeration of all root elements"
  split is not otherwise interpreted.

The following directives were previously listed here and are now
applied (pinned in `spec/expressir/p28/configured_uos_residuals_spec.rb`
and `xsd_configured_residuals_spec.rb`): `no-tag`, `inverse`,
`synthetic`/`new` entity types, `tag-source`/`tag-values`,
nested-aggregate `flatten`/`aggregate-content`, `aggregate` element
configuration, `implementation`, `ref`, `generate-keys` key/keyref
constraints, `inheritance` mapping derivation, `type-tag` on
non-entity data types, `double-tag` on aggregates, `content="ref"` on
non-entity values, `attribute-content` on sequence-of-elements
aggregates, schema `namespace` aliases, schema `include`,
`containerObject`, `additionalObject`, `uosEntity`, `rootEntity`,
`defaultObjectType`/`defaultRootObjectType`.

## Acceptance

- The clause 8/10 fixture corpus reads and writes with round-trip
  parity (value-identical populations).
- Configuration directives parse, validate and resolve per clause 10.
- Default binding writer/reader and XSD specs stay byte-identical for
  inactive configurations.

## Status: done (#1006); D-04 residuals applied (#1032)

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
  `configured_uos_residuals_spec.rb`, `xsd_configured_residuals_spec.rb`,
  `document_spec.rb`, `spec/expressir/commands/p28_spec.rb`.
- Docs: `docs/_pages/p28.adoc`, `docs/_guides/compat/interchange.adoc`
  (D-04), `docs/_guides/compat/toolchain.adoc`, `README.adoc`.
