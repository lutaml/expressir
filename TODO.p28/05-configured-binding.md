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
  `tagless`, `use-id` and `flatten` (10.3.6); non-rectangular (ragged)
  values under `flatten="true"` use the 9.8.5.3 multi-dimensional
  representation: `arraySize` carries the maximum dimension sizes and
  each deepest-value instance element carries the `pos` indices of its
  position (9.8.5.3 deprecated ragged-`LIST` rule; 9.8.5.4 forbids
  ragged rows by requiring equal `LIST` row sizes);
- `synthetic` entity types (10.3.3.1/8.5.4.5): complexType over the
  union of accessors and the synthetic instance element; `new="true"`
  entity types (10.3.3.2): a new complexType and instance element
  without replacing the base entity, and in uos a context-schema
  instance element named by the `name` option whose population record
  keyword is the new entity name and whose parameter list is the
  configured `attribute` list (9.3);
- `inverse` (10.3.5/8.6.2/9.3.1.3): kept declared INVERSE attributes
  (select/keep/keep-all), `invert` creates a new explicit attribute on
  the associated entity with minOccurs/maxOccurs, and the inverted
  explicit attribute is by-reference only and honours the inverse
  `keep` (omitted altogether when its related set is empty, 9.3.1.3
  NOTE). In uos the values of kept declared INVERSE attributes and of
  invert-created attributes are derived from the population's explicit
  relationships and encoded by-reference; the reader reconstructs an
  omitted inverted explicit attribute from the encoded inverse values
  (an inverted explicit aggregate is rebuilt as a set in
  associated-instance order, per the 9.3.1.3 NOTE that it is
  effectively `SET [0:?] OF`);
- `ref` (10.2.19) and `implementation` (10.2.21): verbatim XML Schema
  type definitions and `xs:attribute`/`xs:element` refs; in uos an
  attribute/inverse `ref` replaces the accessor QName (XML attribute
  form when `attribute-content` applies, element form otherwise) and
  encodes the value by its nominal EXPRESS type (entity values
  double-tag by reference, other values attribute-tag), with the
  configuration's schema namespace declarations on the uos root;
  attribute `implementation` keeps the nominal 9.4/9.5 encoding.
  Entity/container `implementation` declarations are parsed by
  `Xsd.implementation_declaration`, the derived instance/carrier
  elements use the declared type name, external namespaces are imported
  via `external_schema_locations` `xs:import` declarations, and
  `P28::Validation` compiles the derived schema with the user-supplied
  XML Schema documents (see Closed D-04 residuals below);
- `inheritance="true"` (10.2.15/8.5.4): single-supertype extension
  chains with `xs:sequence`, supertype substitution groups and
  inherited slot order; multiple supertypes fall back to the
  inheritance-free mapping. Attribute redeclarations (8.5.4/8.6.2.4):
  class 1 (default; `generate-keys="false"`, 4.2) ignores redeclared
  attributes and derives the 8.5.4.2 extension; class 2
  (`generate-keys="true"`) derives the 8.5.4.3 restriction type
  (identifier = entity XML name, per the 8.5.4.3 form and example; the
  bullet's `-temp` suffix conflicts with both and is treated as the
  8.5.4.4 intermediate-type convention) for redeclarations-only and the
  8.5.4.4 intermediate `-temp` restriction plus extension for
  redeclarations with additional attributes or renamed redeclarations;
  restriction particles nest to match the extension chain, and
  redeclared accessor attributes are respecified;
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

## Closed D-04 residuals (#1094)

The four D-04 residuals are closed and pinned in
`spec/expressir/p28/validation_spec.rb` with fixtures/goldens under
`spec/fixtures/p28/` (`year_map.*`, `implementation_demo.*`,
`ref_demo.*`, `container_demo.*`); the divergence register
`docs/_guides/compat/interchange.adoc` records the resolution and the
one documented extension:

- `map="xs:year"` lexical encoding (10.2.13.2): the standard's
  `xs:year` is not a W3C XML Schema datatype and clause 9 defines no
  lexical form, while the NOTE states that choosing `year` also affects
  the encoding. Expressir defines the extension `Expressir::P28::Year`:
  the derived schema declares a target-namespace simpleType `xs-year`
  restricting `xs:string` with `-?(0[0-9]{3}|[1-9][0-9]{3,})` (the W3C
  gYear lexical core without a timezone); the uos writer encodes the
  INTEGER value as the zero-padded year lexical form (`2026` -> `2026`,
  `5` -> `0005`, `-5` -> `-0005`, `12345` -> `12345`) and the reader
  accepts the canonical year lexical plus the 9.5.3 integer fallback
  (`-?[0-9]+`), rejecting any other lexical form. `xs:year` resolves
  through attribute, inverse and defined-type map directives and the
  XSD validates the writer's output.
- `implementation` (10.2.21): the user-supplied type definition is
  emitted verbatim; the entity instance element is typed by the
  implementation's declared type name (`Xsd.implementation_declaration`
  enforces a single named `xs:complexType`/`xs:simpleType` for entity
  implementations) and the accessor receives the type specification as
  its data type. Clause 9 keeps the nominal 9.3.1.1/9.4/9.5 encoding;
  `P28::Validation` compiles the derived schema against the user
  construct and reports deterministic validation results (validity
  remains the user's responsibility, 10.2.21 NOTE).
- `ref` external declaration content model (10.2.19): the derived
  schema emits `xs:import` declarations for the external namespaces
  supplied through `external_schema_locations`; `P28::Validation`
  compiles the referenced user XML Schema documents with the derived
  schema, and `P28::Validation.external_declaration` resolves the
  referenced element/attribute declaration (kind, type, namespace) from
  the user documents. uos keeps the ref accessor form and nominal 9.4
  encoding; validation records whether the external declaration accepts
  it.
- `containerObject` `implementation` root enumeration split (10.3.7.3):
  the implementation is parsed as a named `xs:complexType`; the
  replacement type name types the abstract carrier element and the
  context uos complexType extension base, while the context uos
  extension supplies the root-element choice. An implementation that
  itself enumerates root elements (`xs:choice`) is rejected with a
  `UsageError`, keeping the standard's split explicit; validity against
  the user construct is recorded through `P28::Validation`.

The following directives were previously listed here and are now
applied (pinned in `spec/expressir/p28/configured_uos_residuals_spec.rb`
and `xsd_configured_residuals_spec.rb`): `no-tag`, `inverse` (including
uos values of kept declared INVERSE attributes and invert-created
attributes, 9.3.1.3), `synthetic`/`new` entity types (including uos
instances of `new="true"` entity types, 10.3.3.2),
`tag-source`/`tag-values`, nested-aggregate
`flatten`/`aggregate-content` (including ragged `flatten="true"` values
via the 9.8.5.3 multi-dimensional representation), `aggregate` element
configuration, `ref` and attribute `implementation` in uos,
`generate-keys` key/keyref constraints, `inheritance` mapping
derivation (including 8.5.4.3/8.5.4.4 attribute redeclarations in
class 2 and the class-1 redeclaration exception), `type-tag` on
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

## Status: done (#1006); D-04 residuals applied (#1032, #1049) and closed (#1094)

- `Expressir::P28::Configuration`
  (`lib/expressir/p28/configuration.rb`): full clause 10 parse,
  validation, includes, select patterns, directive precedence and
  effective-directive queries.
- `Expressir::P28::TypeInfo` (`lib/expressir/p28/type_info.rb`):
  defined-type/aggregate/fundamental resolution and instance-element
  wrapper names shared by the configured faces.
- `Expressir::P28::Year` (`lib/expressir/p28/year.rb`): the
  `map="xs:year"` extension lexical mapping (10.2.13.2).
- `Expressir::P28::Validation` (`lib/expressir/p28/validation.rb`):
  derived + user-supplied external XML Schema compilation/validation
  and external declaration lookup (10.2.19/10.2.21/10.3.7.3).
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
  `validation_spec.rb`, `document_spec.rb`,
  `spec/expressir/commands/p28_spec.rb`; fixtures/goldens
  `spec/fixtures/p28/{year_map,implementation_demo,ref_demo,container_demo}.*`.
- Docs: `docs/_pages/p28.adoc`, `docs/_guides/compat/interchange.adoc`
  (D-04), `docs/_guides/compat/toolchain.adoc`, `README.adoc`.
