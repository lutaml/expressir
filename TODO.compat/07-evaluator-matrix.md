# 07-evaluator-matrix — Evaluator conformance matrix

 ISO 10303-11 Annex B built-in function coverage of Expressir::Eval, mutation-tested per function. Acceptance: the matrix is generated, cited per clause, and mutation failures fail the suite.

## Status: done

- `Expressir::Eval::BuiltinMatrix`
  (`lib/expressir/eval/builtin_matrix.rb`): the ISO 10303-11:2004
  clause 14 constants, clause 15 functions (15.1–15.29) and clause
  16 procedures (16.1–16.2), every row cited per clause with its
  coverage status; non-standard extensions (`ATAN2`, `BOUNDS`) are
  listed separately. The first task passed `BOUNDS` as 15.6,
  `ATAN2` as 15.4 and `VALUE_UA` as 15.29; issue #1005's audit
  corrected the clause inventory (the real 15.6 is `COS`, 15.29 is
  `VALUE_UNIQUE`) and completed the coverage (`FORMAT`,
  `VALUE_UNIQUE`, `INSERT`, `REMOVE`, `ROLESOF`/`USEDIN` role
  resolution).
- Generated matrix:
  `docs/_guides/compat/eval-builtin-matrix.adoc` — produced by
  `BuiltinMatrix.to_adoc`, deterministic (spec-asserted byte-equal
  across generations), every row present with its clause.
- Mutation-tested per function and procedure:
  `spec/expressir/eval/builtin_matrix_spec.rb` holds, for every
  implemented function and procedure, a clause example [arguments,
  expected, mutation]; the suite fails when a function drifts from
  its example OR when the example stops distinguishing the mutation
  (a surviving mutant fails the suite). Clause-semantics tests for
  the full inventory live in `spec/expressir/eval/builtins_spec.rb`.
