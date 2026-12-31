# Test-suite time audit — 2026-12-14

> **Status (updated after implementation).** Item 1 is **done** — see §8 for
> the landing result and the measured delta. Items 2–4 remain open.

Follow-up to [`ci-test-time-audit-2026-12-06.md`](./ci-test-time-audit-2026-12-06.md).
That audit looked at the **gate** and concluded, correctly, that most of the
87 minutes was compilation rather than test execution. This one looks
specifically at the **test suite** (`make test` / `make check`), because the
complaint is that *the suite itself* has become slow — and it has grown 13 %
(88.9k → 100.5k test lines, 5,994 → 6,529 examples) in the eight days since.

Every number below is measured on this machine (aarch64-darwin, 14 cores,
load average ~8 from other work — so absolute times are pessimistic; ratios
are not). Method: full build, then run, with the suite's own timing formatter
(`test/Seal/TestHelpers/TimingFormatter.hs`) writing `test-timings.txt`.

## TL;DR

The suite is **136.7 s of execution plus ~370 s of compilation** for a cold
`make test`. Two independent problems, and they need different fixes:

| | Cost | Fix | Saves |
|---|---|---|---|
| **Compilation** | ~369 s cold (`-O1`) | build the test suite at `-O0` | **~163 s** (44 %) |
| **Execution** | 136.7 s | bound the runaway QuickCheck generators | **~40–50 s** |
| **Execution** | 136.7 s | parallelise across processes | **~90 s** (see §4 caveats) |

The single biggest execution cost is not a slow test — it is **one bad
QuickCheck generator**. `Seal.Transcript.Conv` is 10 properties and **36.9 s
(27 % of the whole suite)**. The same 100 test cases run in **0.0056 s**
instead of **6.449 s** — a ~1,000× difference — once the generated values are
bounded. One function in `test/Seal/TestHelpers/Arbitrary.hs` is responsible.

I also have to record a **correction to the previous audit**: its headline
recommendation (§3.2, "`-O0` is the biggest untapped lever, ~20 min") is
right about compilation but was never checked against *execution* cost. It is
safe here, but only because I measured it — see §3.1 for the numbers and the
one caveat that makes it worth re-checking after the generator fix lands.

---

## 1. Where the time goes, measured

### 1.1 Compilation vs execution

| Measurement | Time |
|---|---:|
| Cold build, lib + tests, `-O1` (`dist-O1clean`) | **368.6 s** |
| Cold build, lib + tests, `-O0` | **206.4 s** |
| Incremental rebuild after touching one spec file | **15.4 s** |
| Test *execution*, `-O1` | **129–139 s** |
| Test *execution*, `-O0` | **129–133 s** |

So a cold `make test` is **~500 s**, of which **~370 s (74 %) is GHC** and
**~130 s (26 %) is tests**. The suite compiles 597 modules for that: 256
library + 16 `seal-chat-channels` + 14 `seal-gateway-types` + 311 test modules.

(`-O0` and `-O1` execute in the same time because the hot spots are
allocation-bound, not compute-bound — §2. This is worth knowing: it means the
`-O0` change is safe for *timing-sensitive tests*, which was the previous
audit's stated caveat.)

### 1.2 Execution is concentrated in a handful of modules

```
TOTAL 136.7 s / 6,529 examples / 460 modules

   1.  36.87 s   27.0% cum  Seal.Transcript.Conv
   2.  14.40 s   37.5% cum  Seal.ISA.Ops.Repo
   3.   9.65 s   44.6% cum  Seal.Gateway.Send auto-tab
   4.   7.69 s   50.2% cum  Seal.Gateway.AgentIntegration
   5.   6.43 s   54.9% cum  Seal.Gateway.API
   6.   5.84 s   59.2% cum  Seal.Transcript.ConvIndex
   7.   5.27 s   63.0% cum  Seal.Gateway.ApiIntegration (/skill list …)
   8.   4.61 s   66.4% cum  Seal.Gateway.StreamBroker
   9.   3.24 s   68.7% cum  fileCronStore
  10.   3.10 s   71.0% cum  Seal.Transcript.Origin
```

**399 of the 460 modules finish in under 100 ms total.** The tail is short and
the head is one outlier. By example count: top 10 examples = 36.8 % of all
time; top 100 = 73.8 %; top 1,000 of 6,529 = 99.4 %.

### 1.3 The slowest individual examples are properties, not tests

```
 1.  8.78s  Seal.Transcript.Conv > end-to-end write-then-read > …
 2.  6.04s  Seal.Transcript.Conv > diffNew > returns the suffix beyond …
 3.  5.99s  Seal.Transcript.Conv > appendMessages > concatenates written and new
 4.  5.30s  Seal.Gateway.ApiIntegration (/skill list with workdir skills) > local
 5.  4.95s  Seal.Transcript.ConvIndex > buildIndex + readConvLines round-trip > …
 6.  4.00s  Seal.Transcript.Conv > message origin > keeps messages without …
 7.  4.00s  Seal.Transcript.Conv > readConversation . roundTripBody > …
```

Six of the top seven are QuickCheck properties in `Seal.Transcript.*`. Their
names describe trivial work (`appendMessages written new === written <> new`),
which is the tell: the cost is in *making the inputs*, not running the
assertion.

---

## 2. Root cause: one unbounded `Arbitrary` instance

`test/Seal/TestHelpers/Arbitrary.hs`:

```haskell
instance Arbitrary Text where
  arbitrary = pack <$> listOf (elements (['a'..'z'] <> …))

instance Arbitrary ToolResultPart where
  arbitrary = TrpText . pack <$> arbitrary        -- Text, so list-of-chars

instance Arbitrary ContentBlock where
  arbitrary = oneof [ CbText . pack <$> arbitrary
                    , CbToolUse <$> arbitrary <*> arbitrary <*> pure Null
                    , CbToolResult <$> arbitrary <*> arbitrary <*> arbitrary ]

instance Arbitrary Message where
  arbitrary = Message <$> arbitrary <*> arbitrary  -- list of ContentBlock
```

QuickCheck's `listOf` grows with the *size* parameter, and the size parameter
grows with the number of successful tests (default 0→100). Every level
multiplies:

| QuickCheck size | avg total chars in a generated `[Message]` |
|---:|---:|
| 10 | 3,828 |
| 25 | 49,619 |
| 50 | 529,484 |
| 75 | 2,658,691 |
| 100 | **7,009,578** |

That is worse than quadratic. By the last few iterations QuickCheck is
generating and structurally comparing **multi-megabyte** message lists, a
hundred times, to check that list concatenation works.

Measured directly (100 cases, exactly as the property runs them):

| | Time |
|---|---:|
| `appendMessages written new === written <> new` at default sizing | **6.449 s** |
| the same property with `mapSize (const 8)` | **0.0056 s** |

Both pass. **1,150× faster, same coverage of the code under test** — because
`appendMessages` is `<>`; testing it with 7 MB inputs exercises nothing the
small inputs don't.

Isolated cost of the affected module: `Seal.Transcript.Conv` alone allocates
**245 GB** and takes **38 s**, versus **0.16 s** for the same binary matching
nothing.

### 2.1 Blast radius

- 71 `property` sites across 60 spec files.
- 24 spec files import the shared `Seal.TestHelpers.Arbitrary`, and therefore
  inherit the generator — not all of them generate `[Message]`, but any that
  do pay the same price.
- The `Seal.Transcript.*` family (`Conv` 36.9 s, `ConvIndex` 5.8 s, `Origin`
  3.1 s) is essentially all of it.

### 2.2 The fix

One change in `Arbitrary.hs`, not 71 test edits: cap the size at which the
composite generators are used. Options, cheapest first:

1. **Bound the leaves.** Make `Arbitrary Text` use `resize`-independent small
   lists (`chooseInt (0, 32) >>= \n -> vectorOf n genChar`), and add explicit
   bounded generators for `ContentBlock` / `Message` so depth cannot multiply.
2. **`mapSize` in the spec.** Each `property` becomes
   `mapSize (const 8) $ property …`. Local, but 71 sites and easy to forget on
   the next test.
3. **A project `Args`.** `Main.hs` uses `hspecWith defaultConfig`; switching to
   `hspecWith (defaultConfig { configQuickCheckArgs = stdArgs { chatty = … } })`
   globally bounds size for every property without touching a spec. This is the
   systemic fix, and it is two lines.

I would do (1) + (3): (1) removes the pathology at the source so no future
spec re-introduces it, (3) is a backstop for any generator added later.
(2) alone is the wrong shape — it fixes the symptom in 71 places.

**Acceptance check:** `Seal.Transcript.Conv` drops from ~37 s to ~1 s and the
suite total drops by ~40–50 s (§5), with every property still passing and no
change to what any of them assert.

---

## 3. Compilation (~370 s of a cold `make test`)

### 3.1 `-O0` for the test suite: recommended, with evidence

`seal-harness.cabal`'s `common settings` sets no `optimization:`, so everything
defaults to `-O1`, test code included. Per-component `optimization: 0` on the
test suite:

| | `-O1` | `-O0` | Δ |
|---|---:|---:|---:|
| Cold build | 368.6 s | **206.4 s** | **−162 s (−44 %)** |
| Execution | 129–139 s | 129–133 s | ~0 |
| Examples / failures / pending | 6529 / 0 / 44 | 6529 / 0 / 44 | same |

Test code does not need optimisation; it needs to run correct assertions. The
library and executable keep `-O1`.

The previous audit flagged this as needing verification because "laziness and
strictness can change". **I measured it:** execution time is unchanged (both
~130 s) because the hot spots are allocation-bound (§2) and the rest of the
suite is I/O- and sleep-bound (§4.2). The two runs also agree exactly on
6,529 examples / 0 failures — including all timing-sensitive specs
(`Abort`, `Timeout`, `Concurrent`, `StreamBroker`). The risk is lower than
feared, but it is still a change to how the code is compiled, so it should get
several green runs on both platforms before being relied on.

**Sequencing matters here.** `-O0` is only free *while* the suite is
allocation-bound. Once the generator fix (§2) lands, the remaining cost is
real computation, and unoptimised code could get slower. Re-measure execution
time at `-O0` after §2, and if it regresses, keep `-O0` only for modules that
are not hot. This is exactly the interaction the previous audit could not see,
because it never ran the two changes together.

### 3.2 The hardened build is a second full compile

`make hardened` builds the whole tree again with `-f remote-only-untrusted`
into `dist-hardened`. That is correct and already handled for CI (release-only,
per the previous audit). Locally it is opt-in and should stay that way — worth
noting only so nobody adds it to `make check`.

---

## 4. Execution: parallelism (big, but not free)

### 4.1 The headroom

Serial run: **130 s wall, 73 s user CPU** on 14 cores. Most of that gap is
waiting, not computing — 62 s where the process is asleep.

Sleeping and subprocess time is the easy part. Summed `threadDelay` literals
per spec (a lower bound on waiting, since much of it is inside poll loops):

| Spec | Σ threadDelay |
|---|---:|
| `Providers/OllamaReadinessProbeSpec` | 34.8 s |
| `ISA/Ops/AgentSpec` | 32.6 s (largely one `pendingWith` case) |
| `Tools/Exec/TimeoutSpec` | 25.0 s |
| `Logging/ExceptionsSpec` | 10.4 s |
| `Agent/Runtime/Delegation/ConcurrentSpec` | 10.3 s |
| `SourceControl/AccessCheckSpec` | 10.0 s |
| `Agent/LoopSpec` | 6.0 s |
| `SourceControl/CloneSpec` | 5.0 s |

None of this consumes a core, so running independent specs concurrently would
overlap it.

### 4.2 A proof of concept, and why I am not recommending it as the first step

A crude experiment — 44 processes, one per top-level namespace — completed in
**47 s wall with 0 failures**. But it only collected 5,331 of 6,529 examples
(because `-m` filters by a single path prefix and several namespaces overlap
test names), so it is a *floor*, not a plan. Treat "~130 s → ~50 s" as
achievable-in-principle, unproven-in-practice.

It is **not** the first thing to do, for three reasons:

1. **The real floor.** `Seal.Transcript.Conv` is 36 s on its own. Until §2
   lands, no amount of sharding gets the wall clock below ~36 s.
2. **Global state.** 8 specs mutate process-global state that would race:
   `setEnv` (`SignalAdapterSpec`, `Cron/OperationsSpec`, `Gateway/ApiIntegrationSpec`,
   `Gateway/AgentIntegrationSpec`, `Config/PathsSpec`), `setCurrentDirectory`
   (`Tools/Exec/WorkdirFsSpec`, `ISA/Ops/RepoSpec`, `VersionSpec`), plus
   top-level `unsafePerformIO` singletons in `Agent/LoopSpec`, `Phase6a/7a`,
   `SourceControl/CloneSpec`, `Session/AgentMetaCacheSpec`. These must be
   pinned to a serial phase or isolated per process.
3. **hspec's own `parallel` is not applicable as-is.** It parallelises examples
   *within* a process, which is exactly what (2) forbids. Process-level sharding
   gives isolation by construction, at the cost of N× the startup and N× the
   memory — and it needs the CI timing-summary logic in `gate.yml` to aggregate
   N result files instead of one.

So: parallelise **after** §2, as process sharding (not hspec `parallel`), with
an explicit serial list for the 8 specs above. Expected end state ~40–50 s
execution on 6–8 shards.

### 4.3 Cheap wins inside the sleeping

Independent of parallelism, a few specs can simply sleep less:

- `Tools/Exec/TimeoutSpec` sums to 25 s of deliberate long sleeps
  (`10_000_000`, `10_000_000`, `5_000_000`) used as "much longer than the
  timeout". They only need to exceed the timeout, not win a race with it; a
  timeout seam (as `AgentSpec`'s `pendingWith` comment asks for) would remove
  most of it.
- `Providers/OllamaReadinessProbeSpec` has `threadDelay 30_000_000` (30 s) and
  `3_000_000` in its listener fixtures. Verify whether the 30 s one is reached
  on the happy path or only on a timeout path; if the latter, it costs nothing —
  if the former, it is a 30 s bug. (It does not appear in the top-40 examples,
  so it is probably not reached — worth confirming, not fixing blind.)
- `SourceControl/CloneSpec` (5 s) and `ISA/Ops/Repo` (14.4 s) do **real `git`
  clones**. That is genuine integration coverage of a security-relevant path;
  I would keep it and let §2 + sharding absorb it.

---

## 5. Recommended order

Ranked by (seconds saved) ÷ (risk × effort), for a *cold* `make test`:

1. **Bound the `Arbitrary` generators** (§2). Predicted ~40–50 s off
   execution; **measured −44.8 s** (§8). One file, no assertion changed, and a
   prerequisite for anything else being effective. **Done.**
2. **`optimization: 0` on the test suite** (§3.1). ~163 s off compilation, one
   stanza. Re-measure execution time after (1) — see the sequencing caveat.
3. **Audit the `threadDelay` constants** (§4.3). Small, targeted; a real
   timeout seam for `Tools/Exec/TimeoutSpec` is the bulk.
4. **Process-sharded execution** with a serial list for the 8 global-state
   specs (§4.2). ~90 s, but needs (1) to be meaningful and is the only item here
   that touches CI.

1 + 2 take a cold `make test` from **~500 s to ~195 s**, with no test removed
and no coverage lost. Note this is the *complement* of the previous audit, not
a repeat: that one bought compile time by not compiling five times, this one
buys it by compiling each time more cheaply, and adds the first real reduction
in *execution* time.

## 6. What I am not recommending

- **Deleting tests.** Same conclusion as the previous audit and now with better
  numbers: the top 100 examples are 74 % of execution, and they are the
  security-relevant transcript, gateway-send and repo-clone paths.
- **`-O0` without re-measuring.** It is a compile-time win that could become an
  execution-time loss once the suite is compute-bound. Measure both.
- **hspec's `parallel`.** The global-state mutations make it wrong here;
  process-level sharding is the safe form.
- **Touching `Seal.Gateway.ApiIntegration (/skill list with workdir skills)`
  (5.3 s, one example).** It is a single slow integration example, not a
  pattern. Worth a look later; not worth risking now.

## 7. Caveats

- All timings are aarch64-darwin, 14 cores, under load average ~8 (other work
  on the box). Ratios are trustworthy; absolute CI numbers will differ. GH
  runners are 4 vCPU Linux / 3 vCPU macOS, so compilation scales worse there —
  which makes §3.1 *more* valuable in CI than locally.
- I measured `-O0` end to end (build, run, 6,529 pass) but on one platform and
  one run per configuration. The sequencing caveat in §3.1 is real.
- The parallelism figure (§4.2) is a floor from a flawed sharding model that
  under-collected 18 % of examples. It shows the ceiling is high; it does not
  predict the result.
- The timing formatter (fixed in the previous audit) captured 6,529/6,529 rows
  this time — the instrumentation is sound.

---

## 8. What landed (item 1 — bounded QuickCheck generators)

### 8.1 Result

Suite execution, same machine, before and after:

| | Before | After | Δ |
|---|---:|---:|---:|
| Execution (wall) | 136.7 s | **91.9 s** | **−44.8 s (−33 %)** |
| Execution (user CPU) | 72.8 s | **32.5 s** | **−55 %** |
| Examples | 6,529 | 6,541 (+12 guard tests) | — |
| Failures | 0 | 0 | — |
| Pending | 44 | 46 (+2 documented gaps) | — |

Per module, the offenders that motivated this:

| Module | Before | After | Δ |
|---|---:|---:|---:|
| `Seal.Transcript.Conv` | 36.9 s | **0.20 s** | **−99.5 %** |
| `Seal.Transcript.ConvIndex` | 5.8 s | **0.08 s** | −99 % |
| `Seal.Transcript.Origin` | 3.1 s | **0.01 s** | −99.5 % |

`Seal.Transcript.Conv` no longer appears in the top-12 modules at all; the
largest remaining is `Seal.ISA.Ops.Repo` at 12.0 s, which is real `git`
clone work (kept deliberately).

The single property used as the worked example in §2 —
`appendMessages written new === written <> new` — went from **6.449 s to
0.110 s** at full default QuickCheck sizing, still passing.

### 8.2 What changed

- `test/Seal/TestHelpers/Arbitrary.hs`: `Arbitrary Text` bounded to 0–64
  characters via `chooseInt` (not `resize`, so a call site cannot widen it
  inadvertently); new `boundedList` (0–8 elements) used for the lists that
  nest — `Message`'s content blocks, `CbToolResult`'s parts, `AllowList`'s
  elements, and `genSessionId`.
- `test/Main.hs`: `configQuickCheckMaxSize = Just 40` — a suite-wide backstop,
  so a future unbounded generator cannot silently make the suite slow again.
- `test/Seal/TestHelpers/ArbitraryGuardSpec.hs` (new, 12 examples): asserts the
  generated `Message` / `ContentBlock` / `Text` stay small **at any size**,
  and that the variety existing specs rely on is preserved (empty strings,
  multi-character strings, strings longer than `slugify`'s 32-character
  truncation point, both roles, empty and multi-block messages, and every
  `ContentBlock` constructor the generator claims to produce).

The guard spec failed as intended before the fix (largest generated `Message`:
325,106 chars) and passes after (4,488).

### 8.3 A pre-existing gap this surfaced

Writing the constructor-coverage guard revealed that `Arbitrary ContentBlock`
has **never generated `CbThinking` or `CbAttachment`** — so no property over
`Message` has ever exercised thinking blocks or attachments. That is a real
coverage hole, but it is out of scope for a speed change: closing it changes
what existing properties see. Both are recorded as `pendingWith` in the guard
spec with the reason, so they are visible rather than silently absent.

### 8.4 Sequencing note for item 2

§3.1 said to re-measure execution time at `-O0` *after* this lands, because
the suite is no longer allocation-bound: user CPU dropped 55 %, so the
remaining work is more compute-shaped than it was. Re-measure before adopting
`optimization: 0`.
