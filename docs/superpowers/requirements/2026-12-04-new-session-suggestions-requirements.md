# New-session field suggestions — Requirements

**Status**: approved 2026-12-04 (operator answered all five flagged decisions;
the answers are recorded below and are the baseline from here on).
**Branch**: `web/new-session-suggestions`
**Scope**: the web UI's New Session page (`?ui=new`), and the gateway routes behind it.

**Frozen**: 2026-12-04. Changes from here are scope-change requests requiring
human sign-off, not review fixes.

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour, and nothing else. It is the baseline every later
> design and plan is measured against.

### Decisions taken at approval

1. **Fill the fields** (accepted). A proposal is written into the field it
   concerns, marked as a guess, and clearable on its own.
2. **A decision model, not a chat model** (accepted, with an amendment). The
   proposer is a small-cardinality decision model that returns a probability
   for each option of a list Seal supplies — Jev-class. Seal does not have to
   use Jev itself: open-weight decision models with the same request shape now
   exist (`nimble`, `d1`, `tev1`), served by Ollama's `/v1/systemone`, vLLM and
   llama.cpp, and Jev itself is reachable through OpenRouter. **Which one is
   configured is design detail and the operator's setting, not a requirement**;
   the requirement is that whatever is configured answers with probabilities
   over Seal's own candidate lists.
3. **Keep proposing while the person types; gate on probability** (accepted,
   amended). Proposals are re-asked as the message changes, subject to a
   debounce, and a field is only changed when the model's probability for that
   value clears a configured threshold. Consequence accepted: a value the model
   likes but is not sure about leaves the field alone rather than guessing.
4. **Learn from rejections later** (accepted as deferred). V1 learns only from
   the records Seal already keeps. Recording that a guess was cleared, and
   feeding that back, is a follow-up with its own sign-off — it is new state
   about the person.
5. **A gateway route** (accepted). The model call lives server-side, and every
   proposed value is validated against Seal's own lists before it reaches the
   browser.

### Amendments after freezing (operator-approved 2026-12-04)

Three changes were agreed **after** this document was frozen. They narrow the
feature. They are recorded here so this baseline stays the authority on scope,
and so the sections below can be read in their light. Each was agreed by the
operator during the design review, not decided by a reviewer.

**A1 — Branch is not guessed.** This supersedes "branch" wherever the sections
below list it under *What it proposes*, *What it learns from*, constraint 3 and
Done-when 7. Reason: a decision model answers every question in a request in
parallel, so a field that depends on another (branch needs the repository) would
cost a second round-trip.

**A2 — Provider is not guessed separately.** A model candidate is offered as
`provider::model`, so a model guess always carries its provider. A separate
provider question would be both circular and, more practically, unwritable: the
page has no `setProvider`. This supersedes "provider" in the same lists.

The proposed set is therefore **repository, agent, model, machine**.

**A3 — Clearing a guess restores the remembered value, not empty.** This
supersedes "Clearing a guess leaves the field empty (Seal's default applies)" in
*What the user sees*, and Done-when 3's "restores the empty/default field".
Reason: the page already restores the last-used repository and model, so
restoring that value on clear is "leaves it as it was" — the state a person had
before this feature existed — rather than a new empty state. Where no remembered
value exists (agent, machine), clearing does leave the field empty.

---

## Behaviour

Filling in Repository, Branch, Agent, Provider/Model and Machine for every new
session is friction. The page already receives a lot of signal — the first
message the person types — and Seal already keeps a record of every choice made
before. This feature uses both to propose the fields.

**When it proposes.** Once the first message holds a real task description (a
few words, not a single character). It re-proposes as the message changes, after
a debounce, so a person can keep typing and watch the form settle. It stops
proposing while a session is starting.

**What it proposes.** Any of: repository, branch, agent, provider, model,
machine. The proposer is given Seal's own candidate lists and picks among them;
a proposal therefore only ever names something that can actually be used — a
repository Seal knows (registered or previously used), a branch that repository
really has, an agent the session can run, a selectable machine, a usable
provider, and a model of that provider (including a name the person has typed
before).

**How sure it must be.** Each proposal carries a probability. A field is filled
only when that probability clears a threshold; below it the field is left
exactly as it was. The threshold is a setting, so a person who finds the guesses
timid can lower it.

**Where it shows.** A proposed value is *filled into the field*, marked as a
guess, and can be cleared on its own (a small "clear" beside it) or all at once.
It is not a pop-up, a dialog, or a separate step: the person reads the form, sees
the guess, and either starts or changes it.

**What wins.** A field the person has set or changed by hand — before or after a
proposal — is never overwritten by a later proposal. A field whose guess was
cleared stays empty for that session. Nothing changes once Start has been
pressed.

**What it learns from.** The record Seal already keeps: every past session's
repository, branch, agent, provider, model and machine, plus the choices
remembered for the next new session. Nothing new is collected about the person
for this feature.

**When it cannot.** With no decision model configured, or the feature switched
off, or no usable provider able to answer, the page behaves exactly as it does
today and says nothing. If a proposal fails or is refused, the fields keep
whatever they had, and the person is told at most once, briefly — never with a
dialog.

**Cost.** Each proposal is one small decision-model call. It is not one per
keystroke: the message must settle first, and an outstanding proposal is
cancelled when a newer one starts or Start is pressed. A decision model runs in
one forward pass with no output tokens, so the calls are cheap whether it is
local or hosted.

## What the user sees

```
What should the agent do?

┌────────────────────────────────────────────────────────────┐
│ add a retry to the cron parser and cover it with tests      │
└────────────────────────────────────────────────────────────┘
 [repo: acme/widgets ✕guessed]  [Agent ▾ Default (coder)]  [Model ▾ sonnet · anthropic]
 [Branch ▾ main]  [Machine ▾ local]

Guessed from your message and the sessions you have run.
```

- The guess marker is plain text, not colour alone.
- Clearing a guess leaves the field empty (Seal's default applies), not "no
  repository".
- Once every guess is cleared or changed, the line says nothing more.
- A field below the threshold shows nothing — no spinner, no "thinking",
  no placeholder churn.

## Constraints

Invariants a person would notice being violated.

1. **Start is never blocked or slowed.** A proposal is best-effort; a slow or
   failing one changes nothing about the form, the button, or the session.
2. **A proposal never overrides a hand-set field**, and never re-applies itself
   after being cleared.
3. **A proposal never names something unusable** — no unknown repository,
   branch, agent, machine or provider. Starting from a guess must be as safe as
   starting from a pick.
4. **A proposal only ever picks from the candidate list it was given.** The
   model cannot invent a repository or a branch, because it returns one of the
   options Seal supplied, not free text.
5. **No secrets, no vault contents, no attachment contents leave the process.**
   The proposal path sees the message text and Seal's own lists, nothing else.
6. **The message leaves the machine only to the configured decision model, and
   only while the feature is on.** Switching it off means no message is sent for
   proposing, ever.
7. **Nothing new is persisted about proposals.** The final choices continue to
   be recorded exactly as they are today; a guess that was not started is
   forgotten.

## Out of scope

Each is a real gap; none is *this* problem.

- **The CLI/TUI and the chat channels.** Web New Session page only.
- **Suggesting the message itself**, attachments, or the front-matter toggle.
- **Starting a session automatically**, or changing any field after Start.
- **Learning from cleared guesses / rejections** (decision 4, deferred).
- **Training or fine-tuning a decision model** on Seal's history. V1 asks a
  general decision model; it does not build one.
- **Multi-user profiles.** One person per install, as today.
- **Changing today's defaults when no proposal is made.**

## Done when

1. Typing a task description on New Session fills at least the fields a person
   most often gets wrong (repository, agent, model) when the history and the
   message support it, and the values pass the form's existing validation.
2. A proposal whose probability is below the threshold leaves its field
   untouched; asserted at both sides of the threshold.
3. Clearing a guess restores the empty/default field, and a later proposal does
   not fill it again.
4. Changing a field by hand stops proposals for that field for that session.
5. With no decision model configured, the feature switched off, or no usable
   provider, the page is byte-for-byte the current behaviour in what it shows
   and enables.
6. Pressing Start while a proposal is in flight neither delays the start nor
   alters the fields.
7. A proposal never returns a repository, branch, agent or machine that is not
   in Seal's own lists — asserted by a test that feeds the proposer decoys.
8. `make check` passes, and a test fails against pre-change code (the "no field
   is filled from the message" assertion is exactly the gap).

## Notes for the design phase

Not requirements — facts the design should not have to rediscover.

- The page already loads agents (`/api/agents`), providers + models, machines,
  repositories, `ui_state.json` (`last_options`, `custom_models`,
  `repo_history`) and branches per registered repo.
- `SessionMeta` already stores `provider`, `model`, `agent`, `machine`,
  `repo_url`, `repo_branch` per session; `listSessions` reads them all. That is
  the learning corpus, already on disk.
- The gateway calls providers from handlers today (`handleProviderTest`),
  through `SetupDeps.sdResolveProvider`, re-reading config and the vault handle
  each call. No opcode is involved, so the "opcodes never touch `~/.seal/`"
  rule is not at risk — keep any new state in a gateway-handler path too.
- **Decision-model request shape** (shared by Jev, Ollama `/v1/systemone`, vLLM,
  llama.cpp): a `state` (text or JSON) plus named typed questions. `choice`
  takes 2–26 options on Ollama (up to 255 on Jev) and returns the chosen option,
  a probability per option and a confidence; `noul` returns P(true); `score`
  returns a probability-weighted level. `confidence` is not the chance the
  answer is right — gate on the per-option probability, as decision 3 says.
- Ollama ≥ 0.35 serves `/v1/systemone` locally (`nimble` 9B Apache-2.0, `d1` 3B,
  `tev1` 4B); OpenRouter serves `typesafe/jev-1.13`; a self-hosted vLLM 0.32+ or
  llama.cpp serves the same route. Seal's existing providers cover the first
  two; the third is a base URL away.
- Option counts are small, so candidate lists must be trimmed and ranked before
  asking (repo history is already capped at 32; Ollama's `choice` caps at 26).
  Trimming strategy is design detail, but requirement 4 depends on it.
- Branch names must parse via the existing `mkBranchName` path; the page
  already has a per-repo branch loader.
- The page's existing `touched` ref already tracks "the person chose this
  themselves" for the model and repository — proposals must use the same idea.
