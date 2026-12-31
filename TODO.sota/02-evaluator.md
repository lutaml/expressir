# 02 — The evaluator: run EXPRESS

The SOTA-defining capability: execute the language. Functions and
WHERE rules evaluated over Part 21 populations — the line between a
toolchain that reads EXPRESS and one that runs it. No open
implementation has this (eengine's --validate is the cautionary tale).

## Steps (each ships)

1. Value model + expression core: IMMUTABLE value classes (NUMBER
   family, STRING/BINARY, LOGICAL, enumeration, aggregate arrays as
   frozen structs), literal → value, pure expression evaluation
   (operators per 01's domain table), environmental lookup through a
   Scope chain. Interface: `Expressir::Eval.expression(ast, env)`.
2. Function interpreter: parameter binding (incl. VAR semantics),
   LOCALs with initializers, IF/CASE/REPEAT/compound/RETURN, ESCAPE/
   SKIP, recursion with depth guard. Builtin set A (math/string,
   ISO 10303-11 15.x): SIN..BLENGTH class.
3. Instance-aware builtins: TYPEOF, USEDIN, EXISTS, QUERY (lazy
   binding), attribute access through the model's computation layer
   (Entity#all_explicit_attributes, supertype_closure, redeclaration
   resolution — TODO.eengine/03), complex-instance (GROUP) access.
   Builtin set B (instance/aggregate: SIZEOF, HIBOUND..).
4. WHERE-rule checking: `Expressir::Rules.check(population, schema)`
   → per-instance, per-rule results with the failing subexpression
   path. Wraps the P21 Validator's structural tiers (TODO.eengine/06)
   into semantic validation.
5. Differential: eengine where its validate answers; property-based
   round-trips otherwise (evaluate a rule against a corpus population,
   cross-check pure-Ruby reference impls for builtins). If hot loops
   dominate, drop the evaluation core to expressir-rs (option B) —
   gate on measured need, not speculation.

## Design constraints

- The evaluator consumes the SAME model the parser produces — no
  parallel AST.
- Errors are notes/exceptions carrying node + path, never exit.
- Determinism: no reliance on hash order (corpus QA depends on it).

## Acceptance

- Annex-level worked examples (function bodies from ISO 10303-11)
  evaluate to the documented results.
- WHERE evaluation over the Annex H population: every rule provably
  passes; a seeded-fault population fails the intended rule only.


- Step 1 (value model + expression core): done — `Expressir::Eval`
  (Values/Environment/Expression autoloads): ISO 10303-11 ch.12
  arithmetic with result typing, logical tables (12.4), relational
  orderings (12.2.1), IN (12.2.3), LIKE (12.2.5, table 11 patterns),
  intervals, aggregates (tables 16-18 incl. element singletons), and
  QUERY. Indeterminate (`?`) propagates per clause. Function calls
  raise until step 2. Spec `spec/expressir/eval/expression_spec.rb`.
- Grammar bug fixed en route: `factor`'s `** rhs` capture was dropped
  by the builder (`2 ** 3 + 1` parsed as `2 + 1`); build_factor now
  emits EXPONENTIATION.
- Step 2 (function interpreter + builtin set A): done — functions
  with parameter/local binding, assignment (incl. indexed), IF/CASE,
  WHILE/UNTIL/increment REPEAT with SKIP and env-carrying ESCAPE,
  RETURN (falling off the end is an error per 13.7), recursion.
  Builtins: the clause 15 functions and clause 16 procedures (audited
  against ISO 10303-11:2004 below; issue #1005), plus the clause 14
  constants CONST_E/PI and the TRUE/FALSE/UNKNOWN/? literals. NOTE:
  the logical value symbols live in Values::LOGICAL_* constants — bare
  :true/:false literals get rewritten to booleans by Lint/BooleanSymbol.
- Step 3 (instance-aware evaluation): done — Values::Instance over
  P21 population records with P21-data-to-value conversion (arrays →
  aggregates, `#id` → instances, enums/binaries mapped); attribute
  access through the Environment's Part 21 slot mapping (inherited
  then own, same order as the P21 validator, incl. complex records);
  TYPEOF (unqualified + schema-qualified names), USEDIN, EXISTS.
  Fixtures: spec/fixtures/eval/population.{exp,p21}.
- Step 4 (WHERE-rule checking): done — `Expressir::Eval::Rules.check`
  evaluates every instance's entity domain rules with SELF and the
  mapped attributes bound (bare names and SELF\attr both resolve);
  statuses pass/fail/unknown/error; a rule is violated only when it
  evaluates false (9.4), indeterminate is not a violation.
- Step 5 (differential): done as substituted — eengine's --validate
  aborts on bare p11 (TODO.eengine/06 step 3 finding), so the
  differential face is the mutation sweep: corrupting one instance
  attribute fails exactly the intended rule and no other (rules spec).

## Built-in coverage audit (issue #1005)

Audited against ISO 10303-11:2004 (ed. 2):
- clause 14 built-in constants (14.1–14.7),
- clause 15 built-in functions (15.1–15.29),
- clause 16 built-in procedures (16.1–16.2).

Implementation: `Expressir::Eval::Builtins`
(`lib/expressir/eval/builtins.rb`) owns clause 15 dispatch and the
clause 16 list operations; clause 14 constants resolve in
`Expressir::Eval::Expression`; `Expressir::Eval::Interpreter` handles
procedure statements and VAR rebinding. Specs:
`spec/expressir/eval/builtins_spec.rb` (clause semantics, Tables 20/22
for FORMAT) and the mutation matrix
`spec/expressir/eval/builtin_matrix_spec.rb` (generated doc
`docs/_guides/compat/eval-builtin-matrix.adoc`).

The pre-existing matrix had drifted from the 2004 edition: `BOUNDS`
was cited as 15.6 (15.6 is COS), `ATAN2` as 15.4 (15.4 is the
two-argument ATAN(V1, V2)), `LOG`/`LOG2`/`LOG10` all as 15.16, and a
non-existent `VALUE_UA` as 15.29 (15.29 is VALUE_UNIQUE). The matrix
now lists the true 14.1–16.2 inventory; `ATAN2` and `BOUNDS` are
registered as non-standard extensions.

| Clause | Built-in | Status | Notes |
|---|---|---|---|
| 14.1 | CONST_E | implemented | `Expression::BUILTIN_CONSTANTS` |
| 14.2 | `?` | implemented | `Expression.evaluate_reference` → `Values::INDETERMINATE` |
| 14.3 | FALSE | implemented | logical literal |
| 14.4 | PI | implemented | `Expression::BUILTIN_CONSTANTS` |
| 14.5 | SELF | implemented | bound by Rules/instance env; outside a context raises |
| 14.6 | TRUE | implemented | logical literal |
| 14.7 | UNKNOWN | implemented | logical literal (was evaluated as FALSE; fixed) |
| 15.1 | ABS | implemented | |
| 15.2 | ACOS | implemented | condition -1.0 <= V <= 1.0 |
| 15.3 | ASIN | implemented | condition -1.0 <= V <= 1.0 |
| 15.4 | ATAN | implemented | ATAN(V1, V2): atan(V1/V2), V2=0 ±pi/2; single-arg form kept as extension |
| 15.5 | BLENGTH | implemented | `%` literal prefix stripped; Part 21 hex → bits |
| 15.6 | COS | implemented | |
| 15.7 | EXISTS | implemented | ? → false; logical unknown → true |
| 15.8 | EXP | implemented | |
| 15.9 | FORMAT | implemented | symbolic 15.9.1, picture 15.9.2, standard 15.9.3 (Tables 20/22) |
| 15.10 | HIBOUND | implemented | declared upper index (ARRAY) / upper bound (BAG, LIST, SET); `?` when unbounded/undeclared |
| 15.11 | HIINDEX | implemented | declared upper index (ARRAY) / actual element count |
| 15.12 | LENGTH | implemented | |
| 15.13 | LOBOUND | implemented | declared lower index (ARRAY) / lower bound (BAG, LIST, SET), 0 when undeclared |
| 15.14 | LOG | implemented | condition V > 0 |
| 15.15 | LOG2 | implemented | condition V > 0 |
| 15.16 | LOG10 | implemented | condition V > 0 |
| 15.17 | LOINDEX | implemented | declared lower index (ARRAY) / 1 (BAG, LIST, SET) |
| 15.18 | NVL | implemented | |
| 15.19 | ODD | implemented | |
| 15.20 | ROLESOF | implemented | SCHEMA.ENTITY.ATTRIBUTE roles incl. USE/REFERENCE interface chains |
| 15.21 | SIN | implemented | |
| 15.22 | SIZEOF | implemented | declared element count (ARRAY) / actual element count |
| 15.23 | SQRT | implemented | condition V >= 0 |
| 15.24 | TAN | implemented | odd multiples of pi/2 yield `?` |
| 15.25 | TYPEOF | implemented | simple/aggregate, entity closure + SELECT membership, defined-type chains, extensible enumerations, USE/REFERENCE interface names |
| 15.26 | USEDIN | implemented | role filter (SCHEMA.ENTITY.ATTRIBUTE, interface-chained); empty R reports every usage |
| 15.27 | VALUE | implemented | 7.5.3 integer/real literal grammar; non-literals → ? |
| 15.28 | VALUE_IN | implemented | signature (C, V); unknown rules incl. indeterminate elements |
| 15.29 | VALUE_UNIQUE | implemented | false beats unknown; indeterminate pairs are not equal |
| 16.1 | INSERT | implemented | 0 <= P <= SIZEOF(L); VAR L rebinding |
| 16.2 | REMOVE | implemented | 1 <= P <= SIZEOF(L); VAR L rebinding |

Counts: 7 clause 14 constants + 29 clause 15 functions + 2 clause 16
procedures = 38 standard built-ins, all implemented and tested.
Extensions beyond the 2004 standard: `ATAN2` (quadrant-aware
atan2), `BOUNDS` (evaluated aggregates `[1, size]`), single-argument
`ATAN`.

### Fixed in this audit

- `UNKNOWN` was evaluated as FALSE, and the 12.4 logical tables
  collapsed any unknown operand to unknown (FALSE AND unknown must be
  FALSE, TRUE OR unknown must be TRUE); indeterminate `?` treated as
  unknown per 12.4.
- `PI`, `CONST_E` and `?` were unbound identifiers; resolved in
  `Expression.evaluate_reference` (`Interpreter::BUILTIN_CONSTANTS`
  dead code removed).
- Binary literals kept their `%` prefix (`BLENGTH(%01010010)` was 9);
  Part 21 binary hex digits were treated as bit strings.
- `VALUE_IN` had its arguments reversed against 15.28 and missed the
  unknown rules; `VALUE_UNIQUE` was missing (registered as the
  non-existent `VALUE_UA`).
- `VALUE` returned 0.0 for non-literal strings instead of ?; signed
  strings are not literals (7.5.3).
- `ATAN` ignored V2 and only computed atan(V1); 15.4 is ATAN(V1, V2).
- `ROLESOF` always returned the empty set and `USEDIN` ignored R;
  both now resolve roles from the population slot mapping (including
  inherited attributes attributed to their declaring entity and
  references nested in aggregate attributes).
- `TYPEOF` only handled instances; it now names simple/aggregate
  values, entity closure and SELECT membership, and enumerations.
- `FORMAT` was not implemented; clause 16 `INSERT`/`REMOVE` were not
  implemented (procedure calls raised).

### Implemented in issue #1031

- Declared aggregate bounds (8.2.1-8.2.4) travel on `Values::Aggregate`
  (`bounds: Values::Bounds`) through Part 21 attribute conversion (nested
  aggregate element types included), local-variable declarations and
  assignments, and function result declarations. HIBOUND/HIINDEX/LOBOUND/
  LOINDEX/SIZEOF answer the declared bounds per 15.10/15.11/15.13/15.17/
  15.22: ARRAY returns its declared indices and element count; LIST/SET/BAG
  return the declared lower bound (0 when omitted, 8.2.2-8.2.4) and upper
  bound (`?` when omitted or `?`); unknown declared bounds yield `?`.
  Aggregate indexing honours the ARRAY declared lower index and returns `?`
  outside LOINDEX..HIINDEX (12.6.1).
- TYPEOF follows defined-type chains, extensible-enumeration extensions
  (8.4.1 `BASED_ON`/extending relationships in the schema's interface
  context), extensible SELECT extensions and USE/REFERENCE interface names
  (renames and chained USE, 11.1-11.3) for aggregates, enumerations and
  entity instances; values carry their declared type from attributes,
  locals, parameters' actual values and function results (15.25 NOTE).
- ROLESOF/USEDIN emit and accept the full interface-chained role-name set
  (`THIS_SCHEMA.LINE.START` + `THAT_SCHEMA.LINE.START`, including chained
  USE renames) resolved through the schema's interface graph (15.20, 15.26).
- User-defined procedure calls (13.8, 9.5.2, 9.5.3) are interpreted:
  local variables with declared types, non-VAR parameters by value, VAR
  parameters written back to variables, aggregate elements and instance
  attributes, RETURN without expression (13.7), nested PROCEDUREs in an
  enclosing algorithm scope (modifying outer-scope variables, 9.5.2), and
  entity instance mutation through arguments (9.5.1 NOTE, 13.2).

### Documented residuals (out of scope, with reason)

- Declared-type identity of simple values: NUMBER-family, STRING, BINARY
  and LOGICAL values are Ruby natives with no declaration identity, so a
  defined type over a simple type (`TYPE posint = INTEGER;`) is not named
  by TYPEOF; aggregate, enumeration and entity-instance declaration chains
  are tracked (the 15.25 worked examples are aggregate types).
- Nested FUNCTION declarations and algorithm-scoped CONSTANT declarations
  inside a function/procedure body are not resolved by the interpreter
  (schema and imported functions, and nested PROCEDUREs, are callable);
  ALIAS statements remain unimplemented.
- Interface resolution locates foreign schemas through the model's parent
  chain (same file / compiled repository); an interface whose target
  schema is absent from the loaded model contributes no chain names.

## Status: done
