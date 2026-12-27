# Learnings — context-window choice prompt

<!-- Feature: the context-window choice prompt (6 WUs, branch fix/context-window-prompt) -->

## What the session analysis found (the motivation)

Session `20261225-182350-602` was compacted **103 times with no prompt**: the
approval gate commit `c83ac1ec` had been deleted wholesale by `4f61c806`
("replace truncation with compaction", −1555 lines). The gate's *requirements*
were still on disk and still said, verbatim, that they applied to compaction.
Lessons:

- **A deleted behaviour leaves its requirements behind.** Before designing a
  "new" feature, grep the git log for the same words: the shape (and usually
  the exact copy constants) already exists in history. `git show <commit>^:file`
  is the fastest way to recover an ADT and its tests.
- **An unasked compaction is not "the loop retrying" — it is a missing gate.**
  The 103 compactions each cost 2–4 minutes; the fix was not performance work
  but asking first.
- **A design review gate can catch a contradiction the author cannot see.**
  Two round-1 blockers were "the unattended path is unreachable" and "unattended
  and no-answer are the same value `\"\"`" — both are type-level, invisible in
  prose. The `ChoiceAnswer = ChoiceNoPerson | ChoiceReply Text` ADT is the fix.

## What was load-bearing in the code

- **Recovered gates need their access-control edge re-checked.** The deleted
  gate's `opcodeCaps` was restored, *and* a new delivery-side guard
  (`mayAnswer`) was needed: a peer session's `SESSION_SEND mode=answer` resolves
  the oldest `AkAskHuman` for the session, so registering the prompt without
  that guard would let a sub-agent choose Compact for the person. Guard at the
  **delivery** seam, not only at the registration seam.
- **`where`-bound loop functions cannot see `do`-bound locals.** `goWithRetry`
  is a `where` binding inside `runTurnWithCompletions`; `entries` (read in the
  `do` block) was invisible to it until threaded as a parameter. A reviewer
  found this; a `let`/`where` scoping check is cheap and worth doing before
  writing a diff.
- **A per-turn latch is a record, not a bool.** `TurnLatches { tlWarned,
  tlChoice }` threaded through `go`/`goWithRetry`/`handleResponse` kept the
  choice prompt and the every-turn warning to once per turn across tool-loop
  re-entries and a degenerate retry. Without it, a retry re-asked the person.
- **A "print the same line once per turn" test needs a re-entry.** The naive
  fixture does not re-enter `goWithRetry` with `due` still true; the fixture
  only tells the truth if the re-entry actually happens (a failed compaction +
  a tool call). Assert an observable side effect (the notice list) rather than
  the counter, or the latch is not really pinned.
- **The compact notice is only true when a checkpoint was actually produced.**
  `when (isJust mNew) $ ccContextNotice noticeCompact` — a failed summarization
  must not claim "summarised for the request just sent".
- **`opcodeCaps` must actually be applied.** A helper that is exported and unit
  tested but never wired is a false sense of safety; the final review caught the
  two `buildSessionRegistry` call sites still passing the un-neutralised caps.

## Process notes

- **Stop the design gate when the findings stop being mechanisms.** The design
  gate ran 6 rounds and the plan gate 2; the last two rounds were stale-line and
  wording fixes. The proportionality rule says stop after three non-substantive
  rounds.
- **An adversarial reviewer can be wrong about a mutation.** It reported the
  latch test as "discriminating" from a code read; an actual mutation (latch
  removed) still passed. Run the mutation — a read is not a measurement.
- **A pre-existing test failure is a re-baseline, not a fix.** `Seal.Command.Model
  > list shows a configured section default` fails on a clean `main` on this host
  (the host's live ollama config). Confirm on a clean tree (`git stash`) before
  treating it as yours; record it as pre-existing in every validation log.
