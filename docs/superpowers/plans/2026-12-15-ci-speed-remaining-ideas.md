# CI speed: the ideas we analysed but have not done

Handoff for the next session. This document is **only the unstarted work**. What
already shipped is listed in one line at the end (§9) so you know what not to
re-measure.

Companion docs (both already on `main`):

- [`docs/superpowers/plans/2026-12-15-ci-speed-plan.md`](./2026-12-15-ci-speed-plan.md)
  — the measurement and ranked plan this handoff continues.
- [`docs/ci-test-time-audit-2026-12-06.md`](../ci-test-time-audit-2026-12-06.md)
  and [`docs/test-suite-time-audit-2026-12-14.md`](../test-suite-time-audit-2026-12-14.md)
  — the two earlier audits. Written by humans; treat their *numbers* as
  historical and re-measure, but their *structure* is sound.

Target remains: **≤ 5 minutes** for the ordinary PR gate, from a **61-minute
median** (p90 76, worst 86; 28 successful runs).

---

## 0. Read this first: the shape of the problem

The gate is **one sequential job** per platform (`gate.yml` has a single `gate`
job; `ci.yml` calls it via a matrix of two). Wall clock is therefore the *sum*
of its steps, and the PR's wall clock is the **slower platform's** sum — today
macOS, because `macos-latest` is 3 vCPU against Linux's 4.

Per-step medians over 6 clean PR runs (the anchor for every estimate below):

| Step | Linux (s) | macOS (s) |
|---|---:|---:|
| Haskell test step | **1237** | **1648** |
| Build (`nix build`) | 390 | 608 |
| Populate Nix store | 383 | **984** |
| hlint | 177 | 230 |
| Restore Nix cache | 50 | 204 |
| Frontend types/lint/unit | 37 | 62 |
| Frontend coverage | 33 | 58 |
| Browser tests | 32 | — |
| Push to S3 cache | 22 | 69 |
| Visual check | 14 | — |
| everything else | ~20 | ~100 |
| **Σ** | **2399** | **3936** |

Two levers already in flight cover the test step (item 1) and the store
population (item 3). **The ideas below are what is left.** Ranked by
(seconds saved) ÷ (risk × effort), same convention as the plan.

---

## 1. `hlint -j` — 3.4× faster lint, one flag  ★ best value in this document

**Measured on this machine, just now:**

| Command | Wall |
|---|---:|
| `hlint src/ test/` | **98.2 s** |
| `hlint -j4 src/ test/` | **29.2 s** |
| `hlint -j2 src/ test/` | (verified: same result) |
| `hlint -j` (all cores) | (verified: same result) |

Identical output — `No hints` in every case — so this changes nothing but the
wall time. hlint does not parallelise by default; it accepts
`-j/--threads[=INT] --cmdthreads`.

CI medians are 177 s (Linux) / 230 s (macOS). A 3.4× ratio applied to those is
**~52 s / ~68 s saved**, i.e. **~120 s per PR across both platforms**, for
adding a flag.

**What to change.** Both places, or they will disagree:

- `Makefile`: the `lint` target (`hlint src/ test/`).
- `gate.yml`: the `Lint (hlint)` step.

Prefer `-j` (all cores) over `-j4`, but note the CI runners have 3–4 vCPU, so
`-j4` and `-j` are equivalent there; locally `-j` is much faster. Do **not**
hardcode a number tuned to your machine.

**Watch:** verify on a tree that actually has hints that the hint *set* is
identical, not merely the count — hlint's output ordering is not guaranteed
stable under `-j`. A cheap check: `hlint --json src/ test/ | jq -S . | sha256sum`
with and without `-j`.

**Why this is first:** it is a flag, it is verified, it has no interaction with
anything else in this document, and it is the largest saving here that does not
require redesigning a job.

---

## 2. The frontend runs its tests twice  ★ cheap, verified by reading

`frontend/package.json`:

```json
"test":     "node scripts/check-pins.mjs && npm run lint && vitest run --project core --project ui",
"coverage": "vitest run --project core --project ui --coverage"
```

`npm test` and `npm run coverage` execute **the same two vitest projects**. The
gate runs both, in sequence, as two steps (`gate.yml` "Frontend types, lint and
unit tests", then "Frontend coverage").

The coverage step re-runs the whole suite purely to collect instrumentation.
Vitest can do both in one pass: `vitest run --coverage` still enforces the
thresholds in `vitest.config.ts` (`coverage.thresholds`, which is what the gate
currently gets from the second run), and `--project` filters compose with it.

**Suggested shape:** one step, `vitest run --project core --project ui --coverage`,
followed by the existing `coverage-summary.mjs` job-summary block. Keep
`check-pins` and `lint` where they are — they are fast and catch different
things.

**Expected:** removes one of the two frontend test executions. CI medians are
37+33 s (Linux) and 62+58 s (macOS), so the *test* half of one of them is
roughly **~20 s / ~35 s**.

**Risk: low, and I checked the one thing that could have bitten.** The
thresholds in `frontend/vitest.config.ts` are keyed by **path glob**, not by
project:

```js
thresholds: {
  'src/core/**': { lines: 90, branches: 76, functions: 86, statements: 86 },
  'src/ui/**':   { lines: 17 },
}
```

So a single run covering both projects still reports and enforces each
directory separately — core's numbers cannot satisfy the ui threshold. Merging
the two invocations is safe on that count.

---

## 3. The gate builds the frontend three times  ★ low risk

Three separate Vite builds per gate run:

1. **`nix build`** — `flake.nix`'s `frontendDist` (`buildNpmPackage`), into the
   nix store. This one is *necessary*: the UI is a build input of the binary
   (`Seal.Gateway.Embedded` splices `frontend/dist` at compile time).
2. **`npm run test:visual`** — its script is
   `vite build && node scripts/write-manifest.mjs && playwright test ...`, so it
   rebuilds.
3. **`npm run test:e2e`** — `npm run build` then Playwright. Currently
   `if: false` (disabled, failing against the real gateway), so it costs
   nothing today — *but it will when re-enabled*, so fix it in the same pass.

The visual and e2e builds produce the same `frontend/dist` that `nix build`
already made. Reuse it by building once into `frontend/dist` before the browser
layers and pointing the Playwright configs at that directory instead of letting
their scripts rebuild.

**Also:** `npm ci` appears exactly once (good), but there is **no cache for
`frontend/node_modules`** — every run reinstalls from the lock file. An
`actions/cache` (or `setup-node` with `cache: npm`) keyed on
`frontend/package-lock.json` would remove that. It is currently inside the
"Frontend types, lint and unit tests" step, so it is hard to attribute a number
to; measure it before claiming a saving.

**Expected:** ~1 Vite build. The frontend steps are only 70–120 s combined, and
the build is a fraction of that, so treat this as **tens of seconds**, not
minutes. Worth doing, not worth prioritising over §1 and §2.

---

## 4. Split the gate into parallel jobs  ★ big, but ORDER MATTERS

`hlint` (177/230 s) and the frontend checks (70/120 s) have **no dependency on
the Haskell build at all**, yet they run inside the same sequential job, after
`Build`. Their cost is pure addition.

As separate jobs they overlap, and the PR's wall clock becomes
`max(build+tests, lint, frontend)` instead of the sum.

**Expected:** ~200 s Linux / ~250 s macOS, plus whatever §1 and §2 have already
shrunk them to.

**Blocking condition — read carefully.** Every job starts with an **empty nix
store**. Splitting into four jobs could therefore pay the store population
**four times**. That is why this is item 4 and not item 1 in the plan:

- It must land **after** item 3 (store population) is fixed, **or**
- it must be shaped so that **one** job owns the nix store and passes artifacts
  to the others (`actions/upload-artifact` of `./result`, or a nix
  binary-cache push the other jobs substitute from).

Do not naively add jobs and call it parallelisation. On macOS, one extra job
that misses the cache costs 984 s — more than the entire current hlint step.

**Measure before and after the *whole* workflow**, not the per-job max. It is
easy to make every individual job faster and the PR slower.

---

## 5. Path-filter the browser and visual layers  ★ low risk, small

Browser tests (32 s), visual check (14 s) and the upload steps run on **every**
PR, including backend-only changes that touch no `frontend/` file. Standard
fix: `paths:` filters or a small `dorny/paths-filter` step so a
`src/**`-only PR skips them.

**Expected:** ~46 s off backend PRs; nothing on frontend PRs. Small, but it is
the right *shape* — those layers assert UI behaviour and cannot break from a
Haskell change.

**Caveat:** the nightly workflow is the safety net for a mis-set filter. If you
add filters, ensure the nightly (or a merge-to-main run) still exercises the
unfiltered path, or a frontend regression can slip through on a PR that also
touched `frontend/` in a way the filter missed.

---

## 6. Test-suite RTS `-N` — ★ INVESTIGATED AND REJECTED (do not do this)

`seal-harness.cabal`:

```
executable seal
    ghc-options: -threaded -rtsopts -with-rtsopts=-N     -- line 478

test-suite tests
    ghc-options: -threaded -rtsopts                      -- line 484
```

The executable sets `-with-rtsopts=-N`; the test suite does **not**, so
`numCapabilities` is 1 and hspec's default `concurrentJobs` is `numCapabilities`
— every example runs on one capability.

The obvious theory is that this wastes the available cores, and that specs
blocked on subprocesses could overlap. **I measured it and the theory is
wrong.** The suite binary has `-rtsopts`, so `+RTS -N` can be tested with no
rebuild:

| Run | `-N1` (current) | `-N` (all cores) |
|---|---:|---:|
| 1 | 81.5 s | 82.3 s |
| 2 | 81.9 s | 82.6 s |

Consistently **~0.7 s slower** with `-N`, two runs each, same binary, same
machine. It does not help.

(Method note: I ran the built `tests` binary directly rather than through
`cabal test`, which is what makes `+RTS -N` testable without a rebuild. That
path lacks the dev shell's environment, so the same 7 `Seal.Session.Workdir`
passphrase specs fail in *both* columns — identical in each, so the timing
comparison stands, but do not read those 7 as a `-N` effect.)

Why: extra capabilities only help if examples run concurrently, and they do
not — no spec calls hspec `parallel` (verified: zero hits). With one example at
a time there is nothing to schedule, so the multi-capability RTS adds
coordination overhead and buys nothing. Making it pay would require
example-level concurrency, which the global-state specs in §8.3 forbid.

**Conclusion: leave `ghc-options` alone.** Recorded so the next session does
not repeat this measurement. The lever that would matter is §7, not the flag.

---

## 7. Shard test execution across processes  ★ last, and probably unnecessary

A crude experiment (44 processes, one per namespace) completed in **47 s with 0
failures**, but collected only 5,331 of 6,529 examples because `-m` filters by a
single path prefix and several namespaces overlap. Treat it as a *floor*, not a
plan.

Why it is last:

- The real floor today is the slowest module, `Seal.ISA.Ops.Repo` at **11.75 s**
  (real `git` clone work — keep it). No sharding gets below that.
- 9 specs mutate process-global state (`setEnv`, `setCurrentDirectory`,
  `withArgs`) and 20 use `unsafePerformIO` top-level singletons. hspec's own
  `parallel` is wrong here for exactly that reason; process sharding gives
  isolation by construction at the cost of N× startup and N× memory. Full list
  in §8.
- It touches the CI timing-summary logic, which currently reads one
  `test-timings.txt`.

**When to revisit:** only if execution is *still* a material fraction after
items 1–6. If execution lands near 90 s against a multi-minute step, sharding
saves at most ~60 s and is not worth the machinery.

---

## 8. Reference data you will need

### 8.1 Where suite execution actually goes (measured, 6553 examples, 90.0 s total)

Top modules by summed example time:

| Module | s |
|---|---:|
| `Seal.ISA.Ops.Repo` | 11.75 |
| `Seal.Gateway.Send auto-tab` | 8.80 |
| `watch-all-tabs` | 7.09 |
| `Seal.Gateway.AgentIntegration` | 6.48 |
| `Seal.Gateway.API` | 5.66 |
| `Seal.Gateway.ApiIntegration (/skill list …)` | 5.24 |
| `Seal.Gateway.StreamBroker` | 4.61 |
| `Seal.Gateway.Stream` | 2.62 |
| `Seal.Agent.Loop` | 2.52 |
| `Seal.Providers.OllamaReadinessProbe` | 2.48 |

Slowest individual examples are **5.24 s, 2.77 s, 2.52 s, 2.40 s, 2.18 s** —
i.e. there is no pathological outlier left. The generator fix removed the one
there was (`Seal.Transcript.Conv` 36.9 s → 0.20 s). This distribution is why §7
is last.

### 8.2 Correction: the `threadDelay` sums in the 2026-12-14 audit are NOT costs

That audit lists "Σ threadDelay per spec" as a lower bound on waiting, with
`OllamaReadinessProbe` at 34.8 s and `Tools/Exec/Timeout` at 25.0 s. **The
measured run shows those modules cost 2.48 s and a fraction of a second
respectively.** Verified by reading both:

- `OllamaReadinessProbeSpec:342` sleeps 30 s inside a `neverAnswers` fake
  server, but the test that uses it (`:105`) probes with a **200 ms** timeout
  and asserts the probe returns `RdUnknown` "well under 5 s". The handler is
  abandoned at timeout; it never reaches the 30 s.
- `TimeoutSpec`'s `threadDelay 10_000_000` values sit inside actions that are
  deliberately timed out (`ttcDefaultSeconds = 1`, `tinyTimeout = 50ms`). They
  are never waited out.

**Do not spend time on a "timeout seam" for these specs.** The audit's
suggestion there was based on a source-summed lower bound that the runtime
contradicts. This is the single most likely way to waste a session on this
task.

### 8.3 Global-state specs (blockers for any concurrency work)

`setEnv` / `setCurrentDirectory` / `withArgs` — 9 files:

```
Seal/Channels/Chat/SignalAdapterSpec.hs
Seal/Config/PathsSpec.hs
Seal/Cron/OperationsSpec.hs
Seal/Gateway/AgentIntegrationSpec.hs
Seal/Gateway/ApiIntegrationSpec.hs
Seal/ISA/Ops/RepoSpec.hs
Seal/Tools/Exec/WorkdirFsSpec.hs
Seal/VersionSpec.hs
Seal/TestHelpers/TimingFormatter.hs   (the formatter itself, not a spec)
```

`unsafePerformIO` top-level singletons — 20 files including
`Agent/LoopSpec.hs`, `Gateway/ServerSpec.hs`, `ISA/Ops/RepoSpec.hs`,
`Phase4/5/6a/7aSpec.hs`, `SourceControl/CloneSpec.hs`,
`Session/AgentMetaCacheSpec.hs`.

Any of these that gains a shard or a parallel phase must be pinned to a serial
one.

### 8.4 The `nix develop` entry cost is not a problem

`gate.yml` invokes `nix develop --command …` **12 times**. Entry cost measured
locally: **0.54–0.60 s** with a warm eval cache. Even 12 × 0.6 s is 7 s across
a 40-minute job — not worth restructuring the workflow to avoid. Do not chase
this; it was checked so you do not have to check it again.

### 8.5 `tests.tix` / HPC

The Haskell coverage figure is **reported, not gated**
(`.coverage-thresholds.json`: `"haskell": {"gated": false}`). Anything that
pays compile time to produce it is buying nothing on a PR. Already acted on;
noted here because it is the criterion for judging any future "add coverage
enforcement" proposal.

---

## 9. Already done — do not re-measure

Listed only so you know what is off the table:

- **Test suite via `.#checks`** (shares the library compile with `nix build`) —
  PR #458.
- **HPC moved off the PR gate** to a nightly — PR #457.
- **`optimization: 0` for the test suite** — *investigated and rejected*:
  worth ~10 s, not the 163 s the 2026-12-14 audit claimed, because the
  per-component change leaves the library at `-O1` and the test modules are
  only 18–30 s of a 351 s build (and built *slower* at `-O0`: 30 s vs 18 s).
  Do not revisit without a new reason.
- **Bounded QuickCheck generators** — landed (#454); suite 136.7 s → 90 s.
- **Test execution as a target** — finished as a lever; it is 7.5 % of the test
  step.
- **Nix store population** — being worked separately; three specific defects
  identified in the plan's §9 (a `ghc912` vs `ghc9122` pin that contradicts its
  own comment; one GHC output on no cache; a 5 GB cache cap against a 7.6 GB
  closure).

## 10. Suggested order for the next session

1. **§1 `hlint -j`** — a flag, verified 3.4x, ~120 s/PR. Nearly free.
2. **§2 frontend double-run** — thresholds are path-keyed so merging the two
   steps is safe; re-read `frontend/vitest.config.ts` to confirm. ~20–35 s/platform.
3. **§3 frontend triple build + `node_modules` cache** — after 1 and 2, so the
   remaining frontend time is attributable.
4. **§5 path filters** — small, but it makes the gate's *shape* honest and
   stops backend PRs paying for UI layers.
5. **§4 parallel jobs** — only once item 3 (store population) has landed, or
   with one job owning the store and handing artifacts to the others. Verify
   against **whole-workflow** wall clock, not per-job max.
6. **§7 sharding** — only if execution is still material after the above.
   Probably never.

**Not on the list, deliberately:**

- **§6 RTS `-N`** — measured, makes it ~0.7 s slower. Done; do not repeat.
- **`threadDelay` / "timeout seam" work** — the audit's numbers are source
  sums, not costs (see §8.2). This is the most likely way to waste a session.
- **`optimization: 0`** — worth ~10 s, not 163 s. See §9.
- **`nix develop` entry cost** — 0.54–0.60 s warm, ×12 invocations ≈ 7 s. Not
  worth restructuring for (§8.4).

Report per-PR wall clock for **both** platforms after each change; macOS is the
critical path and it is easy to optimise Linux only.
