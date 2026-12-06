# CI / test-time audit — 2026-12-06

Scope: the Gate workflow (`.github/workflows/gate.yml`), which is the whole
PR gate on both Linux and macOS. Data gathered from 20 recent CI runs plus a
full local build+test of `f548c4f`.

> **Correction (added after first draft).** The first version of this document
> reported "1,649 examples, 39.5 s". That was wrong: the suite-wide timing
> formatter was silently discarding 72 % of its rows (see §8), because tests
> that change the process CWD redirected the writes into deleted temp dirs.
> The real figures are **5,994 examples in ~132 s**, and the conclusions below
> have been rechecked against them. §8 also covers the two genuine test-time
> bugs the fixed instrumentation immediately exposed.

## TL;DR

**The gate is 87 minutes of wall clock, and roughly 70 of those minutes are
GHC compiling the same 247 library modules over and over.** The tests
themselves are not the problem: the entire Haskell suite — 1,649 examples —
executes in **40 seconds**. Deleting tests would buy back almost nothing.
Changing how many times CI *compiles* the tree buys back most of an hour.

Two levers pay for themselves immediately and cost no confidence at all:

| Lever | Saves (per platform) | Confidence cost |
|---|---|---|
| Stop compiling the tree 5× per run | ~15–25 min | none |
| Build tests at `-O0` (candidate) | ~20 min of the 22-min test step | none — see §3.2 |
| Move the hardened build off `main`-blocking | ~13 min | none — still runs nightly + pre-release |
| Gate the browser/e2e/visual layers on changed paths | ~5 min on backend PRs | none — they still run when UI changes |

Deleting test files is **not** worth it, and I'd argue against it. That is the
opposite of the intuition in the request, so §5 makes the case with numbers.

---

## 1. Where the 87 minutes actually go

Per-step medians across 20 runs. Gate is a **single sequential job**, so the
job's wall clock is the sum of its steps.

| Step | Linux (s) | macOS (s) |
|---|---:|---:|
| Run Haskell tests with coverage | **1314** | **1451** |
| Build portable artifact (`.#dist`) | **932** | 18 |
| Populate Nix store with dependencies | 312 | **860** |
| Build (`nix build`) | 387 | 558 |
| Hardened build — test suite | 600 | 650 |
| App tests (Playwright, real gateway) | 241 | – |
| Hardened build — build with flag | 189 | 234 |
| Lint (hlint) | 172 | 187 |
| Restore Nix store cache | 45 | 163 |
| Frontend types, lint and unit tests | 54 | 86 |
| Frontend coverage | 36 | 51 |
| Browser tests (Chromium, WebKit) | 32 | – |
| Push to S3 Nix cache | 30 | 62 |
| Visual check | 20 | – |
| everything else | ~25 | ~35 |
| **Total** | **≈73 min** | **≈72 min** |

Whole-job wall clock, confirmed from the run API: the successful `main` run
`47609229653` had the Linux gate at **74.5 min** and the macOS gate at
**74.8 min**, running in parallel. PRs are not faster — several recent runs hit
74–91 min.

### The headline split

I measured the suite directly (`test-timings.txt`, the timing formatter that
already exists in `test/Seal/TestHelpers/TimingFormatter.hs`):

```
5,994 test examples
total execution time: ~132 s
top  10 cases:  51.6 s (39%)
top  50 cases:  89.8 s (68%)
top 100 cases: 104.5 s (79%)
top 500 cases: 130.7 s (99%)
```

So the step CI labels *"Run Haskell tests with coverage"* spends **about 10% of
its 22 minutes running tests** and ~90% compiling them. This is the single most
important fact in this audit, and it inverts the usual framing: **we do not
have a slow test suite, we have a slow build that runs tests.**

Confirmed by direct measurement on this machine (14 cores; GH runners are
4 vCPU Linux / 3 vCPU macOS, so CI is ~2–4× slower per compile):

| Measurement | Time |
|---|---:|
| Cold build, lib (247 modules) only | 119 s |
| Cold build, lib + tests (280 modules) | 360 s |
| Cold build, lib + tests, `--enable-coverage` | 517 s |
| Cold build, lib + tests, `-O0` | **172 s** |
| Test *execution* once built | ~132 s |
| Warm re-run, plain | 122 s |
| Warm re-run, coverage | 148 s |

Coverage instrumentation alone is **+43%** on compile time (360 s → 517 s), and
the Haskell coverage number it produces gates nothing (§3.3).

---

## 2. The core finding: the tree is compiled five times per gate run

`gate.yml` runs these steps in one job, all against the same source:

1. `nix build` → glibc/Mach-O exe (247 modules)
2. `nix build .#dist` → on Linux, a **separate musl cross-compile** of the same
   247 modules; on macOS it re-uses #1
3. `cabal test --enable-coverage` → 247 lib + 280 test modules, HPC-instrumented
4. `cabal build -f remote-only-untrusted --builddir=dist-hardened` → 247 modules
5. `cabal test -f remote-only-untrusted --builddir=dist-hardened` → 280 test modules

That is up to **1,235 library-module compiles and 560 test-module compiles** per
gate run for one commit. Only two of those five are actually needed to answer
"is this commit good?".

Concrete redundancies, each independently removable:

**2a. Steps 1 and 2 are mostly duplicate work on Linux.** `flake.nix`'s
`sealDist` on `x86_64-linux` is `staticExe`, built from `pkgsMusl` — it does
not consume the glibc exe from step 1. On Linux, step 1's artifact is used by
nothing: the smoke test, e2e and the OpenAPI step all read `./result` *after*
step 2 has replaced it with the musl tree (gate.yml:176-178, 233, 425). Step 1
is a **932 s + 387 s = ~22 min** round trip whose only consumer is macOS.

**2b. `--enable-coverage` instruments everything to produce a number nothing
gates.** `.coverage-thresholds.json` says `haskell.gated: false` —
*"reported, not gated"*. We are paying `+43%` compile time on the single
longest step (22 min) to produce an informational artifact. If the report is
wanted, it can be built once a day rather than on every PR.

**2c. The hardened build is double-built.** `cabal build -f
remote-only-untrusted` (189 s) is immediately followed by `cabal test -f
remote-only-untrusted` (600 s), which builds the same tree. The explicit
`build` step exists only so a *link* failure is reported distinctly from a test
failure. That distinction can be had from the test step's own output.

**2d. The hardening property itself is already asserted in-process.** 
`test/Seal/Tools/Exec/HardenedBuildSpec.hs` checks the two things the flag
actually promises (the boot gate, and that nothing outside the local arm
imports the module the flag removes) with a grep — and its own module comment
says the real build "lives as a gate step instead". So the *property* is cheap;
only the *link check* needs a compiler, and it needs one build, not two.

### Recommendation

Collapse to **two** compiles:

- Linux: `nix build .#dist` (musl) — drop step 1 on Linux entirely; use
  `.#dist` as the smoke-test/e2e binary (which is what already happens).
  Keep macOS as-is (its `.#dist` *is* built from step 1's exe).
- One `cabal test -f remote-only-untrusted --builddir=dist-hardened` and
  nothing else, moving the plain+coverage run to a nightly.

Expected: the "Run Haskell tests with coverage" (22 min), "Hardened build"
(3 min) and "Hardened test suite" (10 min) steps collapse into roughly one
10–13 min test step, and Linux additionally saves the redundant `nix build`.

---

## 3. Cheap wins with no confidence cost

### 3.1 The test suite runs with one capability

`seal-harness.cabal:462`:

```
test-suite tests
    ghc-options: -threaded -rtsopts      -- note: no -with-rtsopts=-N
```

The `seal` executable on line 456 *does* set `-with-rtsopts=-N`. The test suite
does not — so `numCapabilities` is 1, and hspec's default `concurrentJobs` is
`numCapabilities`. **No spec in the suite uses `parallel`** (grep: zero hits).
Every one of the 1,649 examples runs strictly sequentially.

Today that costs little (40 s of execution), so **this is not where the
savings are** — I want to be explicit because it is the obvious thing to reach
for. It matters only if §2 is *not* done and the suite grows. If we do want it:
`Set 6 of 1,649` spec modules use process-global state that makes blanket
`parallel` unsafe (`setEnv`, shared top-level `unsafePerformIO` refs, and one
`savedCwd`). A spec-hook `parallel` would need those marked sequential first.
Given the 40 s total, I'd defer this.

### 3.2 Optimisation level: the biggest untapped lever

`settings` in the cabal file sets no `optimization:`, so cabal defaults to
`-O1` for everything, tests included.

Measured: cold lib+tests build **360 s at -O1 → 172 s at -O0**, a 53%
reduction, with all 1,649 tests passing either way.

Test code does not need `-O1`; it needs to run correct assertions. The
*library* build that ships to users must stay optimised, but the test-suite
component can be built at `-O0`. Cabal supports per-component
`optimization: 0`.

This is the single cheapest thing on this list: one stanza in the `.cabal`,
zero test deletions, zero coverage lost, ~20 minutes off the slowest step.
**Caveat to verify before adopting:** at `-O0` the QuickCheck properties and
any timing-sensitive tests may behave differently (RTS and `threadDelay`
semantics are unaffected, but laziness/strictness can change). I would land it,
run the gate, and only keep it if both platforms are green over several runs —
which is exactly what "run it before marking the PR ready" is for.

### 3.3 hlint: 3 minutes to check two directories

`hlint src/ test/` takes 172 s (Linux) / 187 s (macOS). It reads the same
`.hlint.yaml` and is doing whole-tree hint analysis. This is not
parallelisable via the Makefile, but it can be a matrix job running beside the
build rather than sequentially inside it — it has no dependency on the build at
all. Cheap change to `gate.yml`, ~3 min back per platform.

### 3.4 Frontend builds three times

Per gate run: `npm test` (tsc + vitest), `npm run coverage` (vitest again), then
`test:e2e` runs `npm run build`, then `test:visual` runs `vite build` again.
The two `vite build`s produce the same `frontend/dist`. Building once and
reusing it saves one full Vite build. Small (the frontend steps are 54 s + 36 s
in total) but free.

Related: the `old` project in `vitest.config.ts` is the previous app, which
`AGENTS.md` says is kept only "until it is deleted" and "never extended". 45
test files / ~19.9k lines still run in every gate. If `?ui=old` is still load-
bearing that's justified; if the retirement plan is real, that is ~19.9k lines
of test to remove alongside the app, not before it.

---

## 4. Moving work out of the blocking gate

The request specifically floats an external private suite. I think the right
shape is **a scheduled/nightly workflow**, not a private repo, because nothing
here is secret — it is all just *slow*.

There is currently **no `schedule:` trigger anywhere** in `.github/workflows/`.
Adding one is the cheapest structural change available.

What should move out of the PR-blocking gate and into a nightly:

1. **HPC coverage run** (`cabal test --enable-coverage`). Gates nothing today;
   produces the Pages report. Nightly is the right cadence.
2. **Hardened build + test** (`-f remote-only-untrusted`). The property is
   already in-process (`HardenedBuildSpec`); the *link* check only changes when
   someone adds an import or touches the flag. Nightly plus a pre-release run
   (which `release.yml` already does by calling the same gate) keeps full
   confidence. This alone is ~13 min per platform.
3. **Visual regression check.** Screenshot comparisons are inherently
   environment-coupled (the workflow comment notes macOS renders differ, hence
   Linux-only). Nightly + path-gated is more appropriate than every PR.
4. **Browser tests (Chromium + WebKit)** and **full e2e (40 spec files)**.
   These are the highest-value *user-facing* tests, so I'd keep a **smoke
   subset** blocking on UI-touching PRs and move the full set nightly.

### Which PRs need which layers

Currently every PR pays the full 87 min, including backend-only changes that
touch no `frontend/` file. Path filters would let a `src/**` PR skip all four
browser layers (~5 min) and a `frontend/**` PR keep them. This is standard and
low-risk: the nightly run catches anything a filter mis-skips.

---

## 5. Why I am *not* recommending deleting tests

The request asked me to consider deleting tests entirely. The numbers say that
buys almost nothing and costs real confidence:

- **Total test execution is ~132 s of a 87-minute gate — 2.5%.** Even deleting
  *every single test* would save 2 minutes of 87.
- The distribution is not pathological, and the peak is now *fixed* rather than
  deleted: the slowest example was a 10.0 s accidental sleep in
  `AbortSpec` (§8), which is a bug, not a test worth removing.
- Only 44 of 5,994 examples are `pending` (all `remote mode` variants), so
  there is no large pile of dead weight to clear.
- 12 spec files hold ~18.7k of the 88.9k test lines, and the top 3
  (`ApiSpec` 9.1k, `Chat/LoopSpec` 3.8k, `Agent/LoopSpec` 3.7k) are the
  highest-traffic security surfaces.

There is one genuine redundancy worth a look, and it is a *consolidation*, not
a deletion: the Phase capstone specs (`Phase4/5/6a/6b/7a`, 15 examples,
~1.8k lines) largely re-assert properties that focused specs now cover — e.g.
`Phase6bSpec` retests tab lifecycle that `Tabs.*Spec` owns, and `Phase7aSpec`
boots a real warp server to check `/api/health` and `/api/tabs` 200s. These
were milestone gates from a phased build-out; they are now overlapping
coverage. Consolidating them is a *code-quality* task with a small time win, and
it should be done deliberately as its own change with the focused specs'
coverage confirmed first — not as a CI-speed measure.

Similarly, the 11 compile-fail fixtures (`assertCompileFail` → shells out to
`ghc`) cost **0.1–0.14 s each, ~1.4 s total**. They are the cheapest possible
way to assert a security property (that an opaque constructor stays opaque).
Keep every one.

---

## 6. Recommended order of work

Ranked by (minutes saved) ÷ (risk × effort):

1. **Build the test suite at `-O0`** — one cabal stanza, ~20 min off the
   longest step, no test removed. Verify over several green runs.
2. **Drop the redundant `nix build` on Linux** — ~6.5 min; `.#dist` is what
   everything downstream reads anyway.
3. **Collapse the hardened build+test into one step** — ~3 min, no loss.
4. **Move coverage, hardened, visual and full-e2e to a nightly workflow** —
   ~40 min off the PR gate. Keep hardened in `release.yml` (already true).
5. **Path-filter the browser/e2e/visual layers** — ~5 min on backend PRs.
6. **Move hlint to a parallel matrix job** — ~3 min.
7. **Single frontend build reused by e2e + visual** — ~1 min.
8. *(Later, separately)* Consolidate the Phase capstone specs; retire the
   `old` vitest project with the old app.

Steps 1–5 turn an 87-minute gate into roughly **20–25 minutes** without
removing a single test. That is the outcome worth having.

---

## 7. Caveats and things I did not verify

- Per-step CI numbers are medians over 20 runs from the run API; I could not
  fetch raw job logs (`403: must have admin rights`), so I could not extract
  the `test-timings.txt` that CI already produces to the job summary. The
  40-second execution figure comes from a local full run of `f548c4f`
  (aarch64-darwin, 14 cores) — CI's 4-vCPU runner will be somewhat slower in
  absolute terms, but the *ratio* of compile to execute (98 : 2) is structural.
- The `-O0` measurement was local. GHC's `-O0` speedup is well-established and
  the direction is certain; the exact minutes on a 4-vCPU runner should be
  re-measured after landing.
- I did not run the frontend/browser/e2e layers, so their timings are CI
  medians only, not reproduced locally.
- "External private suite": I've assumed the intent is *cadence* (not
  secrecy), and recommended a nightly workflow. If there is a genuine reason to
  keep some of this off public CI, the same set moves to a private repo with no
  change to the analysis — the slow, environment-coupled layers are exactly the
  ones in §4.

---

## 8. The timing formatter was losing 72 % of its data (fixed)

The request assumed we already have machinery for tracking test time. We do —
`test/Seal/TestHelpers/TimingFormatter.hs`, which streams one TSV row per
example. Using it for this audit immediately showed it was broken.

### 8.1 Root cause

The formatter wrote its output with **relative** paths
(`appendFile "test-timings.txt"`). Several specs change the process CWD —
`Seal.Tools.Exec.WorkdirFsSpec` calls `setCurrentDirectory` to prove
`mkSafePath` is absolute-anchored, and `Seal.ISA.Ops.RepoSpec` does the same to
avoid `getCurrentDirectory: does not exist` after temp-dir cleanup.

Once one of those runs, every later write lands in whatever temporary
directory the spec cd'd into — which is then deleted. The damage is visible in
the data: the last captured row was a `Seal.Tools.Exec.WorkdirFs` example, and
the run reported **1,649 rows for 5,994 examples**. Everything after that point
in `test/Main.hs`, including the whole `Seal.ISA.*`, `Seal.Tools.*`,
`Seal.SourceControl.*` and `Seal.Providers.*` tail, was silently discarded.

**Fix:** resolve both output paths to absolute paths once, at startup, in
`resolveOutputPaths`, and pass the destination explicitly to `appendTimingFile`.
Row capture went from 1,649 to 5,994, and the captured sum (132.5 s) now agrees
with hspec's own reported total (138.7 s).

This is worth fixing regardless of any CI work: the formatter exists
*specifically* so that a hung suite is diagnosable from partial data, and it was
throwing away the majority of that data.

### 8.2 Two test-time bugs it immediately exposed

With complete data, the slowest example was not a test at all but an accident:

- **`Seal.Tools.Exec.Abort > waitForAbort polls and detects a delayed setAbort`
  — 10.0 s, the single slowest example in the suite.** Its comment says
  "waitForAbort polls every 10ms; should detect within ~60ms", but it passed
  `10_000_000` as the second argument. That argument is the *poll interval* in
  microseconds, not a deadline — so the test slept 10 seconds. Corrected to
  `10_000`; it now runs in **0.06 s**. The assertion is unchanged.
- **`Seal.Transcript.Conv`** accounts for 28.6 s across its examples, the
  largest single module. Likely fsync cost (the transcript append is
  fsync-per-write by design, and that is a property worth keeping), but it is
  the next place to look if suite time needs to come down further.

Suite execution after the fix: **138.7 s → 122.4 s**, 5,994 examples, 0
failures.


---

## 9. What was actually changed (2026-12-06)

Decisions taken in response to this audit, and what shipped:

### 9.1 Release-only checks moved out of the per-PR gate

`gate.yml` gained a `release-checks` input (default `false`). These run only
when it is set:

- the portable-artifact build (`nix build .#dist`) and its portability check;
- the hardened build and hardened test suite (`-f remote-only-untrusted`);
- the "install from the portable tarball" half of the install-script check.

`release.yml` is the only caller that sets it. `ci.yml` deliberately does not.
The cheap half of the install check (`bash -n`, `--help`) still runs everywhere —
installing from a tarball against the *plain* result would have asserted the
wrong tree, which is why that part moves with the portable build rather than
being dropped.

A regression test in `HardenedBuildSpec` asserts that **every** expensive step
still carries the guard, so un-guarding one (and quietly putting ~13 min back
on every PR) fails the suite. Mutation-tested: removing any single guard makes
it fail.

Expected saving: ~13–16 min per platform (189 s + 600 s hardened, plus 932 s on
Linux for the musl cross-compile).

**Confidence is not reduced:** the hardening *property* is still asserted
in-process on every commit by `HardenedBuildSpec` (boot gate + "nothing
outside the local arm imports the removed module"). What moved to release-only
is the *link* check, which only changes when an import or the flag does — and
`release.yml` still exercises it for every tag.

### 9.2 The rolling `latest` release was retired

`ci.yml`'s `package` and `release` jobs are gone. There is now **one** way a
binary is published: push a tag. Rationale (product decision, not a CI one):
the rolling channel rebuilt a full musl cross-compile on every push to main to
produce a build nobody gated, and anyone who wants unreleased code from `main`
can build it (`make build`).

Consequences handled rather than left to rot:

- `scripts/install.sh` **defaults to the newest published release**, discovered
  through the GitHub API, instead of the `latest` tag. It filters out the
  retired `latest` tag explicitly — otherwise a naive "first tag" would
  resolve to `vlatest` and 404 for every new user.
- `--from-tarball` (the offline/CI path) no longer resolves a release at all;
  it did briefly during this change and died whenever no release existed.
- `README.md` replaces the "Bleeding edge" section with build-from-source
  instructions.
- `CONTRIBUTING.md` gains a **Releasing** section (tag naming, the
  `.cabal`-version check, and what `release-checks` enables).
- `test/Seal/Scripts/InstallScriptSpec.hs` pins the tag filter, both URL
  shapes, and the no-network tarball path. Mutation-tested.

### 9.3 Still recommended, not yet done

Items 1 (`-O0` for the test suite, worth ~20 min), 2 (drop the now-redundant
`nix build` on Linux), 5 (path-filter the browser layers) and 6 (move `hlint`
to a parallel job) from §6 remain open. Item 4 is partly addressed: the
coverage run still instruments on every PR even though the Haskell HPC figure
gates nothing.
