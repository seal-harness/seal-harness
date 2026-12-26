# Transcript profile (`seal profile`) — Learnings

**Issue** #420 · **PR** #421 · **Branch** `feat/transcript-profile-420`
**Date** 2026-12-07

Six work units, two review gates (7 design rounds, 2 plan rounds), ~80 findings
resolved. All checks green: `make check` (6 083 examples), `make hardened`
(6 068 examples with `-f remote-only-untrusted`), `hlint` No hints.

---

## What the gates bought

Not one blocker across either gate was a matter of taste. Every one was a
factual or arithmetic error in a document, and **eight** would have shipped a
broken or misleading tool:

| Would have shipped | Caught by |
|---|---|
| 531 371 s of operator idle time counted as tool time | measuring the corpus |
| Union-vs-sum span wrong by 13 % | Designer, verified numerically |
| `local` rejected → machine column blank on **100 %** of real rows | Security, grepping `mkMachineName` |
| 1 308 ms duration drift | Architect, verified numerically |
| Approval waits reported as tool time | PM, verified against `Agent/Loop.hs` |
| `ok` column inverted on **44 075** real responses | Completeness |
| Two work units that **would not compile** | Feasibility |
| A security guard that **passes vacuously** | Security + Feasibility |

The pattern worth keeping: **the highest-value review input came from
reproducing a claim, not from reading it.** Three of the eight were only
findable by running the rules or grepping the code. When a design asserts a
number or says "this is guaranteed by X", the reviewer should be asked to
reproduce it.

---

## Harness issues found (upstream candidates)

### 1. `FILE_WRITE` silently succeeds when the parent directory is missing

Writing `src/Seal/Profile/Types.hs` reported success and created nothing,
because `src/Seal/Profile/` did not exist. The failure surfaced later as
`can't find source for Seal/Profile/Types`, which reads as a cabal problem.

**Fix:** create missing parents, or fail loudly naming the directory. A silent
no-op that reports success is the worst of the three options.

### 2. File-write ceiling (~51 KB) truncates content and injects a notice *into* the file

The design document reached 61 KB. A patch crossing the ceiling truncated it
mid-document, wrote `[output truncated at 50000 bytes …]` **into** the file, and
silently dropped sections 10–12. It was untracked, so no git recovery — the tail
had to be re-authored.

**Fix:** truncating a write should be an error, never a partial success with an
in-band notice.

### 3. Source-grep guard specs pass vacuously under the full suite

The in-repo precedent (`CapabilityScopingWorkdirFsFailSpec`) reads relative paths
and asserts "no offenders", so it returns `[]` for a missing file and passes.
My profile guards inherited that and failed *only in the full run*: other specs
`setCurrentDirectory "/"` or leave the CWD inside a deleted temp dir, so
`src/…` resolved to nothing.

**Fix used:** resolve the package root once from `Main.hs`, before any spec body
runs (`Seal.CapabilityScopingProfileSpec.prime`).

**Better fix:** a shared `TestHelpers.RepoRoot` with a prime-at-startup
contract, so future grep guards get this by default. The precedent's own
vacuity should also be fixed — it is currently the sole enforcement of a rule
in one spec and can pass silently.

### 4. `EntryRecord` fixture shapes are undocumented and easy to get wrong

Three fixtures failed because I guessed the on-disk shape:

- `{"envelope":{}}` is **invalid** — `EnvelopeDelta` has no all-default encoding
- `{"stop":"StopEnd"}` is **invalid** — `StopReason` encodes as `{"tag":"StopEnd"}`

Both decode to `Nothing`, so the analyser returned zero rows and the failure
looked like an algorithm bug.

**Fix:** a `TestHelpers` fixture builder for `EntryRecord`
(`turnStart`/`response`/`harnessOp`).

---

## Process learnings (local)

### Measure the whole corpus, cite the absolute count

I reported "58.5 % of responses have no `outcome`" from a 40-session sample. The
full corpus is **70.7 %** (44 075 of 62 306). A reviewer caught it by dividing
the absolute count by my percentage and finding the denominator matched nothing.

**Rule:** measure on the whole corpus, and cite the absolute count beside any
percentage — the percentage moves with the snapshot, the count does not.

### Write the failing test before the large module

The first draft of `Seal.Profile.Render` contained a nonsense chain of nested
`diffUTC` wrappers and a `builderToStrict` that was a bare `error`. It was
rewritten, not patched. The TDD habit is what surfaced it.

### `-Wx-partial` earned its keep three times

It rejected `head` in three separate places. Each rejection was correct; none
was worth arguing with.

---

## Coverage

Haskell coverage is reported, not gated (the frontend's is gated).

| Module | Expressions used |
|---|---|
| `Seal.Profile.Types` | 96 % |
| `Seal.Profile.Render` | 90 % |
| `Seal.Profile.Analyse` | 89 % |
| `Seal.Command.Profile` | 83 % |
| `Seal.Profile.Write` | **69 %** |

`Seal.Profile.Write` is the weakest. Its symlink-parent and hardlink
self-overwrite branches are exercised only through the CLI-level test that
compares byte-identity after a refusal; the `identity`/`canonicalise` helpers
have unexercised arms. Worth a follow-up unit test with a real symlink and a
real hardlink.

---

## One pre-existing flake, not this change

`make coverage` failed once on `Seal.Gateway.Stream › a client connects and
receives hello with protocolVersion + serverStartedAt` (`expected "hello", got
"status"`). It passes 3/3 in isolation and passed on the next full coverage run.
The spec has **zero** references to any profile module. Recorded here so the
next person does not attribute it to this PR.
