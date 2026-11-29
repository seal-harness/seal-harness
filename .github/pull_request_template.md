<!--
Read CONTRIBUTING.md before filling this in.

A reviewer reads this in a fixed order, and the sections below are arranged to
match it:

  1. **Is this change wanted?** — answered by *User impact*, and by nothing
     else. A reviewer should be able to decide from that one section, in about
     ten seconds, whether this is a change the project wants at all. Everything
     below is wasted effort if the answer is no.
  2. **Does it do what it claims?** — *Steps to reproduce* / *Expected* /
     *Actual*, then *How this was verified*.
  3. **Is it done well?** — the diff, the tests, the *Notes for reviewers*.
  4. **Is it safe?** — *Security*.

Write for step 1 first. Most PRs that get closed unmerged were never clearly
about anything a reviewer could want or not want.

The code is assumed to be AI-written and nobody is expected to have read all
of it. What is _not_ assumed is that it runs: a human must have run the change
and seen it do the right thing. Every claim in *How this was verified* should
come from a human watching that happen, not from a reading of the diff.

Delete a section that genuinely does not apply, and say in one line why. A
blank section reads as "did not check", which is worse than "not applicable".
-->

Closes #

## User impact

<!--
The most important section. What does a person experience differently because
of this change? Write it as behaviour, not mechanism: what they see, type, or
stop having to do.

  Bad:  "Threads an AskKind through the pending-ask store and gates on it."
  Good: "Typing in the composer no longer silently answers a pending approval
         prompt. Only the prompt's own buttons can approve or reject it."

Say who is affected — everyone, or only people using a particular feature —
and name the cost of not making the change, if there is one. If a reviewer
cannot tell from this section whether they want it, the section is not
finished.

If the change is invisible to users (a refactor, CI, a dependency bump), say so
in one line and move on. That is a legitimate answer and it tells the reviewer
something useful.
-->

## What changed and why

<!--
How it works, for the reviewer who has decided they want it. Mechanism,
trade-offs, and what you rejected. Keep it short — the diff has the detail.
-->

## Steps to reproduce

<!--
For a bug fix: the numbered steps that show the bug. Start from a clean
checkout, use the smallest reproducer that still fails — not your whole
session, the handful of commands that trigger it. Keep the shape of any
config or payload that matters, with the values redacted.

For a new feature: the same section in the same form, but showing the new
behaviour — the commands or UI path a reviewer follows to see it.

Example:
  1. `seal serve` in one terminal, open the web UI
  2. Start a turn that calls SHELL_EXEC
  3. Type "sure" in the composer and press Enter
-->

1.
2.
3.

## Expected result

<!-- What should have happened. Quote the exact text a user would see. -->

## Actual result

<!--
What happened instead. Paste the real output, error text, log lines, or a
screenshot — the actual content, not a summary of it, so a reviewer can
search for it in the codebase. Redact secrets and tokens; keep everything
else verbatim.
-->

## How this was verified

<!--
**A human must have run this.** Not read it, run it — and seen it do what the
description above claims. The codebase is AI-written and nobody expects you to
have read all of it; what we do expect is that a person executed this change
and watched the result. Say what you ran, and that you saw it.

For a bug fix: run the reproduction above twice — once without this change (it
must fail) and once with it (it must pass). That pair is what shows the fix
addresses the cause instead of hiding the symptom. A test that passes both ways
proves nothing; say so if that is what you have.

For a new feature: what a reviewer should see, and the tests that pin it.

If you could not run part of it, say which part and why — that is a legitimate
answer, and an untested path that is named is reviewable while one that is
implied is not. Silently claiming a verification you did not do is the one
thing that gets a PR sent back.

CI already builds, tests, and lints on Linux and macOS — do not restate that
here. Passing CI is not evidence that the change is correct, and no amount of
green checks substitutes for a person running it.
-->

## Screenshots / recordings

<!--
Delete this section if the change has no user-visible effect.

If a person can see it, show it. The web UI and the TUI both count. This is
not only evidence that the change works — it is the artifact a reviewer looks
at when judging whether the behaviour is *right*, and the thing a discussion
in the PR can point at. A paragraph describing a layout is worth much less
than the layout.

- Bug fix: **before and after**, same state and viewport, so the pair actually
  compares. Use a GIF or short recording when the bug involves motion, timing,
  or a transient state a still frame cannot show.
- New surface: the new surface, plus the states you changed (empty, error,
  loading, disabled) where those are part of the change.
- One line on what to look at. An uncaptioned screenshot gets reviewed for
  aesthetics instead of correctness.

Capture from a real run — `make serve` boots the gateway with the web UI,
`make tui` the terminal UI — not a design file or a mockup. For a terminal
change, a pasted terminal block beats a photo of a screen.

Redact what is private: real session ids, repo URLs, provider keys, chat
handles, `~/.seal/` paths.

Agents: the `visual-review` skill drives Playwright to capture the web UI at
chosen viewports.
-->

## Type of change

- [ ] Bug fix
- [ ] New feature
- [ ] Refactor (no behaviour change)
- [ ] Documentation or configuration
- [ ] Build, CI, or dependency

## Notes for reviewers

<!--
Where to start reading, what you are least sure about, what you deliberately
left out of scope, and any follow-up work this implies. If a decision was
close, say what the alternative was and why you did not take it.
-->

## Security

<!--
This project's trust boundary is the point of it, so answer these even when
the answer is "no". See the trust-level rules in CONTRIBUTING.md.
-->

- [ ] No new path reaches the trust boundary (opcode trust level, `SafePath`,
      `AuthorizedCommand`, SSH or vault handling, `~/.seal/` access).
- [ ] No secret, key, token, or vault content is logged, committed, or
      written to the transcript by this change.
- [ ] If this touches the trust boundary: the section above explains how, and
      the tests cover the refusal path as well as the success path.

<!--
Found a vulnerability? Do not describe it here. Close this and report it
privately — see the security link in CONTRIBUTING.md.
-->
