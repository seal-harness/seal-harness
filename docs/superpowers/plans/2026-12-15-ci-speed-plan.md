# CI speed plan — 2026-12-15

> **Update (same day, after measurement).** §4's diagnosis was too vague, and
> the correction makes item 3 both bigger and cheaper. Read §9 before acting
> on §4.

Target: **5 minutes or less** for the regular PR gate. Today's median is
**61 minutes** (p90: 76, worst: 86). This document is the assessment and the
ordered plan; §7 records what was started immediately.

Follow-up to [`ci-test-time-audit-2026-12-06.md`](../ci-test-time-audit-2026-12-06.md)
and [`test-suite-time-audit-2026-12-14.md`](../test-suite-time-audit-2026-12-14.md).
Those covered, respectively, how many times we compile and how slow the suite
is. Neither looked at the fixed per-run cost or at the *duplicate compile
inside a single job*. This one does, and it corrects two numbers from them.

## 1. Where the time actually is

Per-step medians over 6 successful PR runs, from the Actions jobs API
(`nix-${{runner.os}}-${{hashFiles('flake.lock')}}` cache warm, `release-checks`
off, i.e. the ordinary PR path):

| Step | Linux (s) | macOS (s) |
|---|---:|---:|
| Run Haskell tests with coverage | **1237** | **1648** |
| Build (`nix build`) | 390 | 608 |
| Populate Nix store with dependencies | 383 | **984** |
| Lint (hlint) | 177 | 230 |
| Restore Nix store cache | 50 | 204 |
| Frontend types, lint and unit tests | 37 | 62 |
| Frontend coverage | 33 | 58 |
| Browser tests (Chromium, WebKit) | 32 | — |
| Push to S3 Nix cache | 22 | 69 |
| Visual check | 14 | — |
| everything else | ~20 | ~100 |
| **Σ step medians** | **2399** | **3936** |

Two things follow immediately.

**macOS is the critical path**, at ~66 min against Linux's ~40. The GitHub
`macos-latest` arm64 runner has 3 vCPUs; Linux has 4. Whichever platform is
slower is the PR's wall clock, so macOS work is worth ~1.6× the same Linux
work.

**The gate is one sequential job.** Wall clock is the *sum* of the steps, not
the max. `hlint` (177/230 s) has no dependency on the build whatsoever, and the
frontend checks (70/120 s) do not either — yet they run inside the same job,
end to end. That is free time on the table before any Haskell changes at all.

## 2. Two corrections to the earlier audits

Both earlier audits pointed at the same top item. Both are wrong on the
magnitude, and I measured it rather than reasoning about it.

### 2.1 `optimization: 0` on the test suite is worth ~10 s, not 163 s

The 2026-12-14 audit says `-O0` saves 163 s and recommends it as item 3. That
figure came from building **library and tests** at `-O0` (their table: "cold
build, lib + tests, `-O1` 360 s → `-O0` 172 s"). But the recommendation is
per-component — `optimization: 0` on the `test-suite tests` stanza — and the
**library still builds at `-O1`**, because the test suite depends on it.

So the saving is confined to the test modules. Measured here (aarch64-darwin,
14 cores, warm library in both cases):

| | Wall |
|---|---:|
| Cold `cabal build all --enable-tests` (567 modules: 256 lib + 311 test) | **351 s** |
| Test-component-only rebuild, `-O1` | **18 s** |
| Test-component-only rebuild, `-O0` | **30 s** |

The cold build is ~320 s library and ~20–30 s tests. The test modules are not
where the compile time is, and at `-O0` they took *longer* to build and link
than at `-O1`, not shorter.

Execution agrees that there is nothing to win:

| | `-O1` | `-O0` |
|---|---:|---:|
| `cabal test`, already built | 111 s | 112 s |
| Examples / failures / pending | 6553 / 0 / 46 | 6553 / 0 / 46 |

`-O0` and `-O1` execute in the same time (the hot spots are allocation- and
sleep-bound), so the earlier audit's sequencing worry does not bite — but
neither does the change pay. **Recommendation: drop `-O0` from the plan.** It
is a one-stanza change that buys ~10 s of a 2400-second job. It is not free
(§3.1 of the earlier audit: it changes how the code is compiled, on two
platforms, for a rounding error).

### 2.2 Test *execution* is no longer a target

The 2026-12-14 audit's bounded-generator fix landed (#454) and it worked:
`Seal.Transcript.Conv` 36.9 s → 0.20 s, suite execution 136.7 s → 92.9 s
(measured again here: 92.9 s of hspec time, 111 s wall, 6553 examples, 0
failures).

Execution is now **7.5 %** of the 1237 s Linux test step and **5.6 %** of the
macOS one. Further generator or `threadDelay` work has at most ~90 s left in it
across both platforms, against ~1.2 TB of compile time. It was the right first
move and it is now finished as a lever. Parallelising *execution* (§5, item 4)
is likewise premature: it would shard 90 s, not 1200 s.

## 3. The real finding: the library is compiled twice per job

`nix build` and `cabal test` are two entirely separate build systems with
separate output trees. The gate runs both, in the same job, against the same
source:

1. **Build** — `nix build` compiles all 256 library modules with haskell.nix
   into `/nix/store`. Linux 390 s, macOS 608 s.
2. **Run Haskell tests with coverage** — `cabal test --enable-coverage`
   compiles *the same 256 library modules again* into `dist-newstyle`, plus the
   311 test modules, with HPC instrumentation. Linux 1237 s, macOS 1648 s.

Nothing is shared. `dist-newstyle` is never cached (§4), and the nix store
result of step 1 is only reused by the smoke test.

This is verifiable without building: the two derivations share their library
dependencies exactly.

```
$ nix build --dry-run .                      # the exe
  seal-harness-lib-seal-gateway-types-0.1.0.0.drv
  seal-harness-lib-seal-chat-channels-0.1.0.0.drv
  seal-harness-lib-seal-harness-0.1.0.0.drv     ← same three
  seal-harness-exe-seal-0.1.0.0.drv

$ nix build --dry-run .#checks.<system>.'seal-harness:test:tests'
  seal-harness-lib-seal-gateway-types-0.1.0.0.drv
  seal-harness-lib-seal-chat-channels-0.1.0.0.drv
  seal-harness-lib-seal-harness-0.1.0.0.drv     ← byte-identical hashes
  seal-harness-test-tests-0.1.0.0.drv
  seal-harness-test-tests-0.1.0.0-check.drv
```

So `flake.nix` already exposes the test suite as a derivation that **reuses the
library the Build step just compiled**. Running `.#checks` instead of
`cabal test` removes one entire library compile per job — and the test result
becomes a store path, so it can be pushed to the S3 cache and substituted
later (`main`, release candidates, re-runs).

Secondary but real: `--enable-coverage` is **+43 % compile time** on this step
(measured in the 2026-12-06 audit: 360 s → 517 s cold), and the Haskell HPC
figure **gates nothing** — `.coverage-thresholds.json` says
`"haskell": {"gated": false}`. We pay ~43 % of the single longest step to
produce an artifact nothing reads, on every PR.

## 4. The fixed cost: 984 s of Nix store population on macOS

This is the "~7m to populate the nix store" in the request — and on macOS it is
**16.4 minutes**, the second-largest step in the gate and larger than the entire
Build step.

What it is: `nix develop --command true` realises the dev shell's closure. That
closure is **7.6 GB / 75 buildInputs** here, and on a runner whose store starts
cold it must be downloaded or built (`macos-latest` has 3 vCPUs and a slow
disk). It is then *thrown away*: `cache-nix-action` restores and saves a single
monolithic key

```
primary-key: nix-${{ runner.os }}-${{ hashFiles('flake.lock') }}
```

so **any** `flake.lock` change — including a routine input bump that touches
nothing we use — invalidates the whole cache and re-pays all 984 s. The restore
step's own median (204 s macOS / 50 s Linux) is what a *hit* costs.

Two further gaps, both cheap to close:

- **The S3 push does not cover what the gate actually builds.** It pushes
  `./result`'s closure and the dev shell, but not the test-suite derivations
  nor the toolchain that `nix build` needs beyond the dev shell — so the cache
  we own never serves the two steps that need it most.
- **`hlint` is in the sequential line.** It reads source and a `.hlint.yaml`;
  it needs neither the build nor the frontend. It sits behind the Build step
  purely by file order.

## 5. Ranked plan

Ranked by (seconds saved) ÷ (risk × effort), for the median PR run. The two
platforms are listed because macOS is the critical path.

| # | Change | Saves (Linux / macOS) | Risk | Effort |
|---|---|---:|---|---|
| 1 | Run the test suite through nix (`.#checks`), so it reuses the library `nix build` already compiled | ~700 s / ~1000 s | med | med |
| 2 | Drop HPC from the gate; run `--enable-coverage` nightly | ~340 s / ~450 s | **low** | **low** |
| 3 | Cut the Nix store population cost (see §4) | ~100 s / ~600 s | low | low |
| 4 | Split the gate into parallel jobs (lint, frontend, build+tests) | ~200 s / ~250 s | low | low |
| 5 | Path-filter the browser/visual layers to `frontend/**` | 46 s / — | low | low |
| 6 | ~~`-O0` for the test suite~~ | ~10 s | — | — | **dropped, §2.1** |
| 7 | Shard test *execution* across processes | ~90 s | med | high | defer |

Items 1 and 2 overlap: done together they convert the 1237 s / 1648 s test step
into roughly *execute the tests* plus *compile 311 instrumented modules*. That
is the single change that gets a PR from 40–66 min into the teens. Items 3 and
4 are then what make ≤5 min plausible.

**Order matters between 3 and 4.** Splitting into parallel jobs multiplies the
store population cost: each job starts with an empty store, so four jobs on
macOS could pay 4 × 984 s instead of 1 × 984 s. Item 3 must land before item 4,
or item 4 must keep one job that owns the nix store and hand artifacts to the
others.

**What I am deliberately not recommending**

- Deleting tests. Execution is 7.5 % of the step; nothing is worth removing for
  time. The `git` clone specs (`ISA.Ops.Repo` 12 s) are real security coverage.
- Moving slow tests to a separate operation *by test* (§ the request's
  suggestion). The evidence says the slow layer is *compilation and setup*, not
  any test — so what moves off the PR path should be **whole steps** (item 2's
  HPC report, item 5's visual check), not individual specs. This keeps the
  "run it only before merge/release" escape hatch for things that genuinely do
  not gate a commit, without silently dropping coverage from PRs.
- Touching the frontend layers yet. They are 70–180 s combined and already
  path-filterable (item 5); they are not the problem until items 1–3 land.

## 6. How we will know

The suite already writes `test-timings.txt` per example, and `gate.yml` posts a
"Slowest test cases" table. Add to that, per run, a **step-level** table (the
same medians as §1) from the job API, and track the four numbers that matter:

1. median PR gate wall clock (target ≤ 5 min, from 61)
2. Haskell test step (target ≤ 300 s, from 1237/1648)
3. Nix store population (target ≤ 60 s, from 383/984)
4. count of `--enable-coverage` runs per week (target: nightly only)

A regression in (2) or (3) is the signal that a new dependency or a new
unbounded generator has crept back in. Making (1)–(4) visible on every run is
what stops this drifting back to an hour.

## 7. Started immediately (running while this was written)

- **Session 1 (arrakis): items 1 + 2** — the Haskell test step. Drop HPC from
  the gate (nightly workflow instead), then run the suite via `.#checks` so the
  library compile is shared with `nix build`. Sequenced so the low-risk part
  lands first.
- **Session 2 (mentat, x86_64-linux): item 3** — the fixed per-run cost. Store
  population, cache-key granularity, and what the S3 cache actually covers,
  measured on Linux where the S3 push runs.

Items 4 and 5 are left in the plan: 4 depends on 3's result, and 5 is small
enough to fold into whichever change touches `gate.yml` next.

`tokyo` could not be used: it is `x86_64-darwin`, which this flake explicitly
does not support (`Nixpkgs 26.11 has dropped support for x86_64-darwin`), and
`nix develop --command true` did not complete there in 600 s. `mentat`
(`x86_64-linux`, 8 cores) evaluates the flake and can build it.

## 8. Caveats

- CI step medians are over 6 successful PR runs; the run-level median (61 min)
  is over all 28 successful runs in the last 100. Per-step counts are small
  enough that individual figures could move ±10 %.
- Local compile measurements are aarch64-darwin, 14 cores, load average ~5, so
  absolute times are optimistic against a 3–4 vCPU runner. The *ratios* — the
  test component being 18–30 s of a 351 s build, execution being ~93 s of a
  1237 s step — are the load-bearing part and are not sensitive to that.
- The `-O0` figures (§2.1) are one run per configuration on one platform. The
  direction is unambiguous (the lever has no room to act: the test modules are
  a rounding error either way), but this is why it is *dropped* rather than
  argued about.
- I did not verify that `.#checks` passes in a nix sandbox. The tests shell out
  to `git`, `tmux`, `rg` and `ollama`, and several clone from local fixtures;
  the check derivation may need a toolchain added, or a few specs excluded from
  the sandboxed run and kept in the cabal run. That is the main unknown in
  item 1 and it is why item 2 is sequenced first.
## 8. Caveats

- CI step medians are over 6 successful PR runs; the run-level median (61 min)
  is over all 28 successful runs in the last 100. Per-step counts are small
  enough that individual figures could move ±10 %.
- Local compile measurements are aarch64-darwin, 14 cores, load average ~5, so
  absolute times are optimistic against a 3–4 vCPU runner. The *ratios* — the
  test component being 18–30 s of a 351 s build, execution being ~93 s of a
  1237 s step — are the load-bearing part and are not sensitive to that.
- The `-O0` figures (§2.1) are one run per configuration on one platform. The
  direction is unambiguous (the lever has no room to act: the test modules are
  a rounding error either way), but this is why it is *dropped* rather than
  argued about.
- I did not verify that `.#checks` passes in a nix sandbox. The tests shell out
  to `git`, `tmux`, `rg` and `ollama`, and several clone from local fixtures;
  the check derivation may need a toolchain added, or a few specs excluded from
  the sandboxed run and kept in the cabal run. That is the main unknown in
  item 1 and it is why item 2 is sequenced first.

## 9. Correction to §4: the cache is not merely cold, it is mis-wired

§4 said the 984 s was "a cold store downloading 7.6 GB". Direct measurement
says something more specific and more fixable: **the caches serve the wrong
subsets, and one pin is probably wrong.**

Measured per cache, querying each derivation's *output* narinfo (not its
`.drv` — a common mistake that makes everything look uncached):

| Path | cache.iog.io | cache.nixos.org | our S3 |
|---|---|---|---|
| `nix-tools` | **200** | 404 | 404 |
| `bash-5.3p9` | **200** | **200** | 404 |
| `ghc-9.12.4` | 404 | 404 | **200** |
| `ghc-9.12.4-doc` | 404 | 404 | **200** |
| `ghc-9.12.4-generated` | 404 | 404 | **404** |

Three findings, in order of value:

**9.1 The GHC we compile with is not on `cache.iog.io` at all.** It is on our
own S3 bucket only. But `flake.nix` line 12 says:

> `# compiler-nix-name below: ghc9122 is prebuilt and cached there.`

while lines 107 and 312 set `compiler-nix-name = "ghc912"`. That comment was
written when the alias was `ghc9122`; the code has drifted, and the resulting
compiler is not cached where the comment claims. Either the alias should go
back to `ghc9122` (cheap to test: evaluate the project's GHC, query its
narinfo) or the comment is stale and the S3 bucket is load-bearing. **This is
the cheapest high-value experiment in the plan.**

**9.2 One GHC output is on no cache at all.** `ghc-9.12.4-generated` returns
404 from all three. It may be trivial, or it may be what forces a local build
of a large part of the GHC chain on every cold runner. Establish which before
assuming it is harmless.

**9.3 The GitHub Actions cache is capped below the closure size.**
`gate.yml` sets `gc-max-store-size-linux: 5G` / `gc-max-store-size-macos: 5G`,
but the dev-shell closure measures **7.6 GB**. If the action evicts at save
time to fit that cap, the restored cache can never hold the whole closure and
every run must repopulate the remainder — which would explain why a "cache
hit" still costs 204 s to restore and 984 s to populate. **Verify the action's
eviction semantics before relying on this**, then raise or remove the cap for
macOS (whose runner has more disk than Linux's). The S3 cache has no such cap,
which is why 9.1's S3 path matters more than the GH Actions cache.

Net effect on the plan: item 3 keeps its size (≤ 60 s target) but the work is
now three specific, checkable defects rather than a vague "warm the cache".
Findings 9.1 and 9.3 are each plausibly worth minutes per run on their own.

**Method note, because it produced a wrong answer once.** An audit script
reported "0 of 472 derivations substitutable" by querying `.drv` hashes. Drv
paths are almost never on a binary cache; *outputs* are. Always resolve
`nix-store -q --outputs <drv>` (and note that a derivation may have several
outputs, each cached independently — `ghc-9.12.4` above is three of them).
## 10. Status of the plan (as of 2026-12-15 evening)

| # | Item | State |
|---|---|---|
| 1 | Test suite via `.#checks` (share the library compile) | **in progress** by a separate session; not landed |
| 2 | Drop HPC from the PR gate → nightly | **landed**, draft PR #457 |
| 3 | Nix store population / cache wiring | **in progress** by a separate session; §9 is the diagnosis it is working from |
| 4 | Split the gate into parallel jobs | not started — blocked on 3 |
| 5 | Path-filter browser/visual layers | not started |

### What item 2 actually removed

`gate.yml` no longer runs `cabal test --enable-coverage`; it runs
`cabal test`. The HPC report, job summary and Pages staging moved verbatim into
`.github/workflows/nightly.yml` (03:17 UTC + `workflow_dispatch`).

This is the smallest of the four levers in absolute terms — it removes the
instrumentation overhead (+43 % of the test step's compile) rather than the
step itself — but it was the lowest risk and it unblocks item 1, which replaces
that same step.

**A latent bug this surfaced, now fixed:** `ci.yml`'s Pages job deleted
`deploy/coverage/main` *before* testing whether the incoming artifact had a
`new-coverage/` directory. With coverage removed from the gate, every merge to
`main` would have wiped the published report and published nothing. The delete
is now inside the conditional. Worth noting as a pattern: the original code
would also have wiped the report on any run where the coverage step failed —
the move just made that the normal case instead of an exception.

### What is deliberately still unknown

- Item 1's sandbox feasibility. The test suite shells out to `git`, `tmux`,
  `rg`, `ssh-*` and `ps`, and writes to `$HOME`; the `-check` derivation has
  none of those in its inputs and gets `HOME=/homeless-shelter`. Adding them to
  the check derivation's `buildInputs` and setting `HOME=$TMPDIR` is the
  expected fix, but it has not been proven to make the suite pass.
- Whether §9.1 (`ghc912` vs `ghc9122`) is real. I confirmed the compiler that
  `ghc912` produces is on our S3 bucket but 404 from `cache.iog.io`, and that
  haskell.nix's `bootstrap.nix` defines `ghc9121`/`ghc9122`/`ghc9123`/`ghc9124`
  but no bare `ghc912`. How `ghc912` resolves, and whether switching the pin
  would substitute from iog, is not yet answered.
