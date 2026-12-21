# Handoff: harness loop hardening — requirements written, awaiting approval

**Date**: 2026-12-21
**Branch**: `feat/tool-output-logs` (pushed, in sync with origin, 8 commits ahead
of `origin/main`; the docs for this work sit on top of the tool-output-logs work)
**Requirements**: `docs/superpowers/requirements/2026-12-21-harness-loop-hardening-requirements.md`
**Research (baseline)**: `docs/superpowers/specs/2026-12-21-harness-loop-comparison-research.md`
**Design / plan**: **not written yet** — this is the first thing to do

## 0. TL;DR

| Fact | State |
|---|---|
| Branch | `feat/tool-output-logs`, pushed, tree clean (3 ignored-ish untracked files, not ours) |
| Requirements | **written, awaiting Mighty's approval** (5 flagged defaults, none decided) |
| Research baseline | committed — six-harness loop comparison, 10 axes, source-level |
| Design doc | **does not exist yet** |
| Implementation plan | **does not exist yet** |
| Code changed | **none** — docs only |

**What the work is.** Fix the harness loop's failure handling: the retry that
duplicates partial text, unreadable tool calls going silent, requests that
don't fit the model's window, no recovery from a prompt-too-long rejection, two
disagreeing retry policies, no compaction, and repeat detection that only
covers two opcodes. Seven behaviours, 22 done-when criteria.

## 1. First thing in the new session

1. Read the requirements doc — it is the frozen-baseline candidate. If Mighty
   has not decided the 5 "Needs your call" defaults, **ask him (one message,
   defaults offered)** and then freeze:

   - set `**Status**: approved (2026-12-21, operator accepted all five defaults)`
     (or record the deviations)
   - from then on, changing a requirement is a scope-change request.

2. **Decide the branch.** The doc header says `feat/harness-loop-hardening`.
   The doc is currently committed on `feat/tool-output-logs` (8 commits ahead
   of main: tool-output-logs feature + exit-code-is-not-a-failure fix + this
   research/requirements). Options:
   - branch `feat/harness-loop-hardening` from this tip (carries the
     tool-output-logs work — only do this if that feature is landing as-is), or
   - branch from `origin/main` and cherry-pick `0daacdac` (the docs commit) —
     the clean choice if tool-output-logs merges first.
   Ask Mighty which; do not rewrite the pushed branch.

3. Write the design doc (`docs/superpowers/specs/2026-12-21-harness-loop-hardening-design.md`)
   → run the **design review gate** (load `design-review-gate` skill; 5
   parallel reviewers) → triage findings into the four buckets (in scope /
   constraint correction / pre-existing / new requirement).
   → write the plan → **plan review gate** (3 adversarial reviewers must PASS)
   → orchestrated execution.

## 2. What's committed (the 8 commits on the branch)

| commit | what |
|---|---|
| `0daacdac` | harness loop hardening requirements + six-harness comparison research |
| `b594350e` | test(tools): cover the exit-code note, the shell verdict, the SEARCH_FILES fix |
| `a8c011bf` | docs: requirements amendment A2 — a non-zero exit is not a failure |
| `92118664` | fix(tools): a non-zero exit code is not a failed tool call |
| `659c2124` | docs: research how harnesses classify tool-call failure |
| `ab69bc58` | fix(web): fold earlier turns while the current turn streams |
| `69a9089b` | fix(tools): let agr decide when to summarize output |
| `b004a50f` | feat(tools): persist complete tool output logs |

Only `0daacdac` is from this work. The rest is the tool-output-logs feature
and the tool-failure-classification amendment.

Also on disk, **untracked and not ours** — do not commit:
`bench/` (25 MB agr benchmark), `seal.log.old` (168 MB), `weeder.toml`.
`*.log` is gitignored but `.old` is not.

## 3. The seven behaviours (one line each; the doc has the detail)

1. **A retried model call leaves nothing behind** — the retry currently reuses
   the same `collectedRef`, so attempt-1 text + attempt-2 text are concatenated.
2. **A tool call Seal cannot read is reported, not swallowed** — bad JSON →
   `invalid JSON in the arguments for FILE_READ: …`; unknown opcode →
   `no such tool: FOO` (not `OpNotFound (OpName "FOO")`); refusal →
   `denied: …`. Covers Ollama's silent drop and Anthropic's non-object input.
3. **Every request fits the model's window** — unknown model window = 128 000,
   provider prefix stripped; budget = window − output cap (not a flat 65 536);
   never send over budget; per-turn tool-output budget (200 KB / 25% of the
   window); `max_tokens` clamped to the model's known output limit and
   settable in `config.toml`.
4. **A too-large request is recovered, once** — prompt-too-long → compact (or
   trim) → retry once → new `FailureCause` "context window exceeded".
5. **One retry policy, one classification** — `max_model_retries` (3) and
   `model_retry_base_delay_ms` (1000) govern provider errors *and* empty
   responses; 2^(n−1) capped 30 s + jitter; `Retry-After` honoured ≤ 10 min;
   one transient table incl. 408/504/529.
6. **Old history is summarized** — checkpoint at 80% of the input budget,
   model-written summary, tail kept by size (~20 K tokens), marker in the
   transcript, full history kept on disk, same checkpoint next turn,
   summarizer failure falls back to drop-oldest.
7. **Repeat detection for every opcode** — warn 2–3 / block ≥4; `ASK_HUMAN`
   and `SHOW_HUMAN` exempt.

**Out of scope (stated in the doc so it isn't re-litigated):** parallel tools,
max-turns wrap-up turn, empty-response nudge, cache-token accounting,
Anthropic thinking signatures, the five opcodes that bypass the output cap
(`SECRET_MANAGE`, `ASK_HUMAN`, `SHOW_HUMAN`, `SKILL_LOAD`, `SKILL_MANAGE load`),
per-model window config, a real tokenizer, the status-bar Context figures, log
pruning.

## 4. The five undecided questions (they have defaults — ask, don't assume)

1. Compaction in this change? default **yes**
2. One retry policy for provider errors and empty responses? default **yes**
3. Per-turn tool-output budget? default **200 000 bytes / 25% of window**
4. Try how hard on a too-large request? default **one** recovery + distinct cause
5. Context window for an unknown model? default **128 000 tokens**

## 5. Design facts already gathered (do not re-derive)

The requirements doc has a full **"Notes for the design phase"** section with
file:line refs. The essentials:

- Loop: `src/Seal/Agent/Loop.hs` — `runTurnWithCompletions` (:225), `go` (:360),
  `goWithRetry` (:368), `handleResponse` (:583), back to `go` (:748).
- Retry bug: `Providers/Class.hs:410` `exponentialBackoff 50_000 <> limitRetries 2`
  via `providerStreamWithRetry` (:416); the loop passes the same `onEvent`
  (Loop.hs:452-469) appending to `collectedRef` (created once at :450). Also
  `ccSend` streams live text from inside `onEvent` — a retry re-sends what the
  person already saw.
- `isTransientError` = 7 substrings at Loop.hs:1023. `classifyProviderError` is
  a separate user-facing classification at `Transcript/TurnFailure.hs:111`.
  `FailureCause` is a closed enum + `causeWire`/`parseCause` + `headlineFor` /
  `renderCause` + `Gateway/Health.hs:210 providerOutcomeOf` — new cause = wire
  change.
- `DispatchError`'s derived `Show` reaches the model at Loop.hs:793, 807, 829.
  `Command/Call.hs:114 renderDispatchError` already renders sentences.
- Malformed args: `Providers/OpenAIStream.hs:226-228` (`fromRight Null`),
  `Providers/OpenRouter.hs:322-324` (`Left _e -> Null`), `Providers/Ollama.hs:301-329`
  (drops the call silently). `StreamToolEnd … Value` (`Class.hs:388`) has no
  slot for a parse error.
- Window table: `Providers/ContextWindow.hs` (unknown → 0). `modelMaxOutputTokens`
  exists in the same file and is used only by the gateway API; note `claude-*`
  says 64 000 while the loop sends 65 536.
- Truncation: `needsTruncation` Loop.hs:408-409; `defaultMaxTokens = 65536`
  (:140, used at :432); `shrinkToFit` gives up at `tcMinKeep = 2`
  (`ContextTruncation.hs:208-214`) and the over-budget request is sent;
  `aggressiveTruncate` is dead (tests only). `EKCompaction` exists
  (`Transcript/Entries.hs:48`, `Reconstruct.hs:145,362`) but nothing writes it.
- Injection markers: `Agent/Injection.hs:105 classifyInjected` — a checkpoint
  message needs a marker there (or should not be an injection).
- `Retry-After` is absent from `src`; provider errors are plain `Text`
  (`httpErrorText`, `Anthropic.hs:221`, `OpenRouter.hs:522`) — headers aren't
  captured today.
- Per-turn limits: `loopLimits` (`Core/TurnEngine.hs:1354`) — a new limit goes
  there so delegated children share it.
- Repeat detection: `ISA/RepeatDetect.hs` — window 16 (:87), scope (:93-94),
  warn/block verdicts (:128-132), note/block texts (:98-107).
- Config: `Config/File.hs:557/558/565`, template `config/templates/config.toml:32-36`.

## 6. Working rules that bit previous sessions

- **`make check` / `make lint`, never bare `cabal`** — outside the Nix shell the
  suite reports failures that are not real. **Two builds must not run at once**
  in one workdir (they collide in `dist-newstyle` and produce a meaningless
  failure log).
- **Pushing**: `git push` over `ssh` fails (`Permission denied (publickey)`) and
  `gh` is not authenticated (invalid keyring token). Push by URL:
  `git push https://github.com/seal-harness/seal-harness.git <branch>` — that
  worked (the repo is in `~/.seal/config/repos.toml` with a PAT). Then
  `git fetch <url> <branch>:refs/remotes/origin/<branch>` to sync the tracking
  ref.
- **The tool-output transform in this session is mangling `rg` output**
  (identifiers replaced with `n`/`ln`). Use `grep -n` or `FILE_READ` for
  anything you need to be exact about.
- `codegraph index` wedges on the 1.1 GB openclaw clone — irrelevant here, but
  don't run it there.

## 7. Pointers

- Requirements: `docs/superpowers/requirements/2026-12-21-harness-loop-hardening-requirements.md`
- Research: `docs/superpowers/specs/2026-12-21-harness-loop-comparison-research.md`
- Precedent research: `docs/superpowers/specs/2026-12-19-tool-failure-classification-research.md`
- Prior-art clones (if you need to re-check a peer): `/Users/zoe/tmp/harness-loop/{codex,hermes-agent,openclaw,opencode}`,
  Claude Code at `/Users/zoe/claude-code/src`, per-harness reports in
  `/Users/zoe/tmp/harness-loop/reports/*.md`.
