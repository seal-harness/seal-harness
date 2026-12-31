# Requirements amendments — the machine a tool call ran on

Appended to `docs/superpowers/requirements/2026-12-19-tool-call-machine-requirements.md`.
That document is frozen; a change to it is recorded here with its approval, and
the frozen body is edited only to match, marked with the amendment.

---

## A1 — "reading a file" is NOT a machine-less call

**Approved**: 2026-12-19 by the operator, during the final cross-unit review.

**Original text** (Behaviour; "Calls that never touched a machine"):

> Tool calls that do not run on a machine (harness-internal and audited opcodes:
> **reading a file**, asking a question, loading a skill) get **no machine
> heading** — they are not grouped under a machine name, because they never used
> one.

**Why it changed** — the example contradicted the code. `FILE_READ`,
`FILE_WRITE` and `FILE_PATCH` are `UntrustedOpcode`s
(`src/Seal/ISA/Ops/File.hs:145,239,327`): they go through the dispatcher's
machine resolution and run on the session machine when the model names none
(`src/Seal/ISA/Dispatch.hs:406`). A file read *does* touch a machine, so it
takes a heading like any other untrusted call.

Reading a file was one of three examples in that sentence; the other two
(asking a question, loading a skill) are Trusted/Audited opcodes and stay
machine-less, so the **rule** the sentence states is unchanged.

**What changed.**

- The example list drops "reading a file": the machine-less calls are the
  harness-internal and audited opcodes — asking a question (`ASK_HUMAN`),
  loading a skill (`SKILL_LOAD`/`SKILL_MANAGE`), and the rest of that family.
  The rule stands: a call that never touches a machine gets no heading.
- A file opcode now gets a heading naming the machine it read from — which is
  the fact this feature exists to show.
- No change to Done-when 4: "calls that never touch a machine are not grouped
  under a machine name" still holds, for the calls that really never touch one.
