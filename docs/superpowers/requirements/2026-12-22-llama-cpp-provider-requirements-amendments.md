# Requirements amendments — llama.cpp provider

Appended to `docs/superpowers/requirements/2026-12-22-llama-cpp-provider-requirements.md`.
That document is frozen; a change to it is recorded here with its approval, and
the frozen body is edited only to point at the amendment.

---

## A1 — a remote llama.cpp address that refuses does not show "Not running"

**Status**: auto-approved (2026-12-22) — the default was put to the operator in
two rounds ("Amendment A1 (proposed) — Default: accept"); the operator replied
"defaults" to the requirements issues and raised no objection. Recorded under
the requirements-capture skill's automated mode; **must be listed in the PR
description**.

**Where it came from.** The plan-review gate (Scope & Alignment, round 3)
observed that the design narrows Done-when 3 ("a second address that is not up
shows Not running") to loopback-only, and that the narrowing rested on an
amendment to a *different* requirements document (the Ollama-instances one).
A design may not narrow a later frozen Done-when on its own authority.

**Original text** (Done-when 3, second clause): "The built-in and an instance
show their **own** badges: a server that is up shows Running while a second
address that is not shows Not running; one still loading shows Loading model."

**What changed.** Done-when 3's "Not running" applies to a **loopback** address
(e.g. `http://localhost:9999`). A **remote** address that refuses shows
**Status unknown**, because a refusal is evidence about this machine only —
the same rule the existing `classifyOllamaReadiness` already applies, and the
rule the operator approved on 2026-12-17 for Ollama instances (amendment A1 to
`2026-12-17-ollama-instances-requirements-amendments.md`).

**What did not change.**

- The local llama.cpp server (`http://localhost:9931`) keeps "Not running" on a
  refused connection, and "Loading model" on the server's 503.
- llama.cpp never reports **Not installed** (Decision 3) and never **No model
  fits**.
- No new readiness state is added by this amendment: `RdLoading` (Decision 3)
  and `RdReadyUnknown` (the probe is keyless, a server started with `--api-key`
  answers 401 on `/v1/models`) stand as the design states.
- Nothing for the frontend to render differently.

**Consequence a reviewer should not re-open.** A remote llama.cpp instance
whose server is down reads **Status unknown**, not "Not running". That is the
approved behaviour, not a defect.

**If the operator declines.** The classifier maps a remote refusal to
`RdNotRunning` for `LlamaCppProvider` only — one row in `classifyLlamaCppReadiness`
and one test — and the design carries a note that llama.cpp would be the first
provider to claim a machine it has never measured is "not running". The rest of
the plan is unaffected.
