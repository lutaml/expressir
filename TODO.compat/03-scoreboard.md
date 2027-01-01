# 03-scoreboard — Cross-implementation scoreboard

 interleaved A/B CPU-time medians per command (parse, compare, validate, flatten) against a pinned reference implementation, published per release and gating regressions (the moxml scoreboard pattern). Acceptance: the scoreboard rides the release workflow; a regression fails the gate.

## Status: done

- Harness: `Expressir::Scoreboard`
  (`lib/expressir/scoreboard.rb`, #545) — interleaved CPU-time
  medians over deterministic synthetic fixtures: parse on both shipped
  lanes (native core vs Ruby grammar), compare, population validate,
  flatten.
- Gate: `rake scoreboard:gate` — fails on a >2x regression against the
  committed baseline (medians swing ~2x on loaded boxes); the baseline
  path is `SCOREBOARD_BASELINE`-overridable, so CI and local
  toolchains gate against their own like-for-like measurement.
- Release riding: `.github/workflows/performance-release.yml` — on
  every completed `release` run (pinned `ubuntu-24.04`, load-settled,
  tree pinned to the released SHA) the scoreboard re-measures, gates
  against the committed CI baseline `scoreboard-ci-baseline.json`,
  and appends the table to the release notes (marked, idempotent
  section). `workflow_dispatch` with `seed_baseline` measures and
  publishes the JSON for committing.
- Specs: `spec/expressir/scoreboard_spec.rb` (harness rows, table
  rendering, gate logic).

## Baseline refresh (2026-12-30, expressir#983)

`scoreboard-baseline.json` re-measured on current main (`702339ce`) —
Ruby 4.0.7, arm64-darwin shared host (load average ~130 at measure
time), CPU-time medians (`Expressir::Scoreboard.run`, 9 reps, 1
warmup) through `rake scoreboard:update`:

| Row | Previous (2026-10-24) | Refreshed |
| --- | --- | --- |
| parse (native) | 0.001792 | 0.001021 |
| parse (ruby) | 0.021723 | 0.004137 |
| compare | 0.010566 | 0.011283 |
| validate | 0.003906 | 0.004005 |
| flatten | 0.002585 | 0.002418 |

The native extension was not rebuilt in the worktree: the installed
expressir 2.5.40 source-gem bundle was loaded against the worktree
`lib` via `-I` (the ext pin `v2.5.25`, parsanol 1.8.34 + VM-first;
main's `v2.5.27` pin adds only the checker's `check_string_no_schema`,
which is not on any scoreboard row), and the rake tasks ran with the
`:compile` prerequisite cleared. The Ruby-lane parse row is ~5x faster
than the original baseline (the parsanol-ruby 1.8 line landed since);
the other rows are within noise.

Gate: `rake scoreboard:gate` (fail on >2x regression) passes against
the previous baseline and against the refreshed one.

## Latency rows (2026-12-30, expressir#1008)

The scoreboard now also carries three latency rows, each measured on
small synthetic fixtures generated into the scoreboard temp dir so the
gate runs in CI without the external SRL corpus (the full-size receipts
stay in `benchmark/lsp_latency.rb` and `benchmark/warm_hydration.rb`):

- `lsp cold open` — `Expressir::Lsp::Document.new` on a generated
  600-entity schema (~90 KB).
- `lsp edit` — `Document#update` alternating between two texts (a
  one-attribute edit).
- `warm hydrate` — `Parser.from_files(..., compiled_set: set)` over 24
  generated 80-entity schemas, with the artifact built once in the
  fixture setup. The row is present only when the native compiled-set
  API is available (CI compiles the ext before measuring).

Refreshed local baseline (`scoreboard-baseline.json`, 9 reps, 1
warmup, shared loaded host): `lsp cold open` 1.137 s, `lsp edit`
1.915 s, `warm hydrate` 0.240 s; the existing rows were re-measured in
the same run. CI seeds/gates `scoreboard-ci-baseline.json` through
`performance-release.yml` as before.

## Baseline refresh (2026-12-31, expressir#1030)

`scoreboard-baseline.json` re-measured on main plus the #1030 LSP
incremental edit fast lane — Ruby 4.0.7, arm64-darwin23 shared host
(load average 58.68 at measure time), CPU-time medians
(`Expressir::Scoreboard.run`, 9 reps, 1 warmup), with the worktree
extension built locally from the v2.5.32 pin
(`ext/expressir_core/expressir_core.bundle`):

| Row | Previous | Refreshed |
| --- | --- | --- |
| parse (native) | 0.000941 | 0.001028 |
| parse (ruby) | 0.006337 | 0.004777 |
| compare | 0.009892 | 0.009361 |
| validate | 0.003532 | 0.004605 |
| flatten | 0.002164 | 0.002848 |
| lsp cold open | 1.137266 | 0.434668 |
| lsp edit | 1.915404 | 0.342151 |
| warm hydrate | 0.240114 | 0.090609 |

Before the #1030 lane the same fixture measured `lsp cold open`
0.4807 s and `lsp edit` 0.4804 s on this host (installed expressir
2.5.47 extension, load average 66.69 at start); the refreshed baseline
uses the locally built 2.5.32-pin extension for every row. The
`lsp edit` row drops from 0.4804 s to 0.3422 s (-29%) on the generated
600-entity fixture; the cold-open path is unchanged (the 0.4807 →
0.4347 difference is run/ext-version variance) and the unrelated rows
move only within loaded-box noise. Full receipts are in
`TODO.sota/04-lsp.md`.

## Baseline refresh (2027-01-01, expressir#1099)

`scoreboard-baseline.json` re-measured on main `6508f2ef` (2.5.54) plus
the #1099 validator/xref/hydration changes — Ruby 4.0.7,
arm64-darwin25 shared host (load average 72 at measure time), CPU-time
medians (`Expressir::Scoreboard.run`, 9 reps, 1 warmup), native
extension bundle copied from the shared checkout:

| Row | Previous (2026-12-31, #1030) | Refreshed |
| --- | --- | --- |
| parse (native) | 0.001028 | 0.000553 |
| parse (ruby) | 0.004777 | 0.003189 |
| compare | 0.009361 | 0.000413 |
| validate | 0.004605 | 0.000536 |
| flatten | 0.002848 | 0.001422 |
| lsp cold open | 0.434668 | 0.141785 |
| lsp edit | 0.342151 | 0.053295 |
| warm hydrate | 0.090609 | 0.054193 |

The refreshed rows cover the merged work since the #1030 baseline
(deep-audit position/symbol changes, native direct-model `from_exp`
lane, LSP symbol/rename delegation, checker linear walk) plus #1099's
P21 validator index and warm-hydration fixed-cost reductions; the
`>2x` gate (`rake scoreboard:gate` logic) re-ran clean against the
refreshed baseline. Full-size scale receipts and the SRL stage split are
in `TODO.max-perf/15-deep-audit-2027-01.md` and
`TODO.parity-ee/19-architecture.md`.
