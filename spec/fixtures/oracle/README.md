# Oracle differential fixtures (issues #1067)

Fixture-level expectations for the differential verification suites
against the two legacy reference EXPRESS tools:

- **eengine** — Express Engine (Common Lisp). Source available at
  `exp-engine-engine`; binary releases at
  https://github.com/expresslang/eengine-releases. The committed
  goldens were captured with 5.1.0 (GIT ID `eeng-5.1.0`, SBCL 2.0.1).
- **EEP** — Eurostep EXPRESS Parser V1.4.45, distributed **binary-only**
  at https://github.com/expresslang/eep-releases (no source is
  published). EEP is a black-box binary oracle: it writes `Model.exp`
  (`-f`), `Model.xml` (`-x`) and `errors.em` into the current working
  directory, prints a version banner and progress ticks to stdout, and
  reports diagnostics as `ERROR:` / `SYNTAX ERROR:` / `REFERENCE ERROR:`
  lines with exit status 1.

The specs in `spec/expressir/oracle/` always check expressir against
the committed goldens here, so CI without any oracle binary still
exercises the expected output shape. When `EENGINE_BIN` / `EEP_BIN` is
available the same specs run the live binary and compare expressir
with it directly; when the binary is absent the live examples skip with
a notice (`rake oracle:differential`).

## Layout

```
eengine/
  schemas/            fixture inputs
  golden/             normalized outputs captured from eengine 5.1.0
eep/
  schemas/            fixture inputs
  golden/             outputs captured from EEP V1.4.45
```

`eengine/golden/manifest.json` and `eep/golden/manifest.json` record the
exact oracle versions, platform, flags and normalization rules.

## eengine capture

All commands ran with `-out-dir <dir>` against `schemas/`:

| Operation | Command |
| --- | --- |
| interface graph | `eengine --dot -graph interface -mode arm_shortform -schema stepmod/data/modules/root/arm.exp -stepmod stepmod [-iface use\|ref] [-depth 1] [-prune leaf]` |
| path graph | `eengine --dot -graph path -mode arm_longform -schema small.exp -entity base,child` (also `child,base`, `holder,base`) |
| supertype graph | `eengine --dot -graph supertype -mode arm_longform -schema small.exp -entity child` (also `base`) |
| pretty | `eengine --pretty -mode arm_longform -schema small.exp` |
| cleanup parens | `eengine --cleanup_parens -schema small.exp` |
| compare | `eengine --compare -mode arm_longform -trial_schema small-revised.exp -reference_schema small.exp` |
| compare outputs | same plus `--patch-output -patch_schema_name generated_patch --xml-output` |
| patch | `eengine --patch -mode arm_longform -schema small.exp -patch_schema small-patch.exp` |
| patch references | `eengine --patch -mode arm_longform -schema rename-references.exp -patch_schema rename-references-patch.exp` |
| validate | `eengine --validate -schema validate_schema.exp -population population.p21` (and `population-invalid.p21`) |

Normalization applied before committing goldens:

- **dot** — the GraphViz body without `//` comment headers or blank
  lines (eengine and expressir write different provenance comments).
- **supertype** — canonical JSON: digraph name, node id→label map,
  clusters (duplicate `subgraph cluster_<schema>` blocks merged as
  Graphviz merges them), sorted edges. eengine emits one subgraph block
  per entity; expressir groups per schema; the canonical form is equal.
- **express** — the EXPRESS text from the `SCHEMA` line onward
  (eengine's provenance header carries absolute machine paths).
- **compare** — canonical JSON of the declaration-level notes eengine
  prints: added/removed `(kind, name)` pairs and modified declarations
  with their inner change lines.
- EEP outputs carry no machine paths (the XML `application/@source` is
  the relative fixture filename), so the EEP goldens are committed
  byte-for-byte.

## Regenerating

Re-run the commands above with the new oracle binary and update the
goldens and the `manifest.json` version/capture fields. The always-on
specs fail as soon as expressir's output drifts from the updated
goldens; the live specs compare expressir directly with the running
binary. The generator-free capture scripts used for the 2027-01-01 run
are summarized by the commands above.

EEP on Apple Silicon: the released macOS binaries are x86-64; run them
through Rosetta and point `EEP_BIN` at a small wrapper script:

```sh
#!/bin/sh
exec arch -x86_64 /path/to/eep-macos-12-x64 "$@"
```
