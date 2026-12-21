# Requirements amendments — Ollama instances

Appended to `docs/superpowers/requirements/2026-12-17-ollama-instances-requirements.md`.
That document is frozen; a change to it is recorded here with its approval, and
the frozen body is edited only to point at the amendment.

---

## A1 — a remote instance does not show "Not running"

**Approved**: 2026-12-17 by the operator, in response to a plan-review-gate
finding (Scope & Alignment, round 2).

**Original text** (Decisions taken 1): "A remote instance shows Running / No
models / **Not running** / Status unknown and never 'No model fits'."

**Why it changed.** "Not running" is not reachable for a remote host, and
deliberately so. `classifyOllamaReadiness` (`Seal/Providers/OllamaReadiness.hs:130-135`)
emits `RdNotRunning` / `RdNotInstalled` only when `opHostKind` is
`OhDefaultLoopback` or `OhLoopback`; a connection *refusal* from any other host
is `RdUnknown` ("Status unknown"). An existing test states the rule —
"refused + other host -> RdUnknown (never claim not-installed for a LAN host)"
(`test/Seal/Providers/OllamaReadinessSpec.hs:38-40`) — on the ground that a
refusal is evidence about *this* machine only, and Seal's own PATH and binary
say nothing about a machine it cannot see.

So the enumerated list in Decision 1 was wrong about one state, not the
classifier. The classifier's rule is upstream, tested, and shared with the
built-in `ollama` when its `base_url` points at another machine.

**What changed.** Decision 1's list reads: a remote instance shows
**Running / No models / Status unknown**, and never "No model fits".

**What did not change.**

- Decision 1's purpose and its guarantee: a remote instance never makes a
  RAM-fit claim ("No model fits"), because `readTotalRam` reads *this*
  machine's RAM.
- The local (loopback) Ollama keeps today's behaviour, including "Not running"
  and "Not installed".
- `classifyOllamaReadiness` is unchanged. No new readiness state, and nothing
  for the frontend to render differently.
- A remote daemon that is down shows **"Status unknown"** — "we do not know",
  which is what Seal can honestly say about a machine it has never measured.

**Consequence a reviewer should not re-open.** A remote instance whose daemon
is down reads "Status unknown", not "Not running". This is the approved
behaviour, not a defect.
