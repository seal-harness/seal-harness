# Bug capture: making it discoverable — Brainstorm

**Status**: Brainstorm. No direction chosen. No code written. Nothing here is a plan.
**Date**: 2026-12-09
**Subject**: PR #429, `web/recording-button` — the **Record** button in the top bar.
**Requirements (frozen)**: `docs/superpowers/requirements/2026-12-07-session-recording-requirements.md`
**Design (Rev 3)**: `docs/superpowers/specs/2026-12-07-session-recording-design.md`

---

## The diagnosis, before the options

The brief says the problem is that "Record" is *bare and self-describing* and
nobody clicks it because nothing says **when** to. That is true and it is not the
whole problem. There are three distinct reasons a person with a bug in front of
them does not press the button, and they call for different fixes. Every option
below is a bet on which one dominates.

### 1. Vocabulary — the label names the mechanism, not the motive

"Record" is what the code does. The person's situation is "this is broken and I
can't describe it." Mighty's diagnosis. Cheap to fix, and the requirements doc
currently forbids it.

### 2. Timing — recording is forward-looking; noticing is backward-looking

This is the constraint nobody has priced in. **You have to start recording
*before* the bug happens.** Motion is ephemeral: the panel jitters for 400 ms
while a reply streams, and by the time your eye has decided "that was wrong" it
is over. The current affordance asks the person to *predict* the bug, then
reproduce it on command while the browser's picker is in the way. For the exact
case the PR was written for — a jitter during streaming — that is a bad fit.

No amount of top-bar copy fixes this. Only placement (Option C) or a
retrospective mechanism (Option F) touches it.

### 3. Purpose — capture currently leads nowhere

The recording lands in **Downloads** and stops there. It is not attached to a
message (PR body, follow-up 1), the agent cannot see it (PR body: provider
payloads carry images, not video), and there is no report it feeds. So the
person's honest calculation is: three clicks, a window picker, a permission
decision, a 60-second wait, a dialog, a file in Downloads — **and then I still
have to write the report myself.** Against typing one sentence. Prose wins
because it is cheap, not because it is good.

Corroborating evidence in the repo: `ui/setup/ReportDialog.tsx` is a complete,
polished "Report for the maintainers" dialog — and it is reachable **only** from
setup error cards (`ConnectResult.tsx`, `VaultStep.tsx`). The reporting concept
already exists and is marooned in onboarding. That is a smell, and Option D
proposes to use it.

---

## What every option must not break

Stated once, so the option write-ups can be short.

1. **Nothing is uploaded; nothing is silently captured.** No background
   recording, no rolling buffer, no auto-attach.
2. The privacy property is **a type, not a promise** — `createRecorder` receives
   `Pick<Ports['clock'], 'now'|'setTimer'>` and a `save` function, so `http`,
   `upload` and stores are not in reach (`core/recording/recorder.ts`). Any new
   surface that touches bytes must keep that shape, and the three `oxlint`
   overrides (`core/recording/**`, `ui/recording/**`,
   `ui/platform/recordingDevice.ts`) must cover it.
3. The existing `MediaRecorder` implementation, the 60 s cap, and the
   preview/save/discard flow are **reused**. The brainstorm has no business
   rewriting them.
4. No new visible control may make the top bar overflow at 390 px — `e2e/43-recording.spec.ts`
   asserts nothing in `.topbar *` ends past `clientWidth`, and `.topbar` is a
   `height:52px` flex row with **no wrap** (`seal.css:180`).

---

## The options, ranked

Ranking is expected value per unit of cost, not effort alone. **A is a component
of B, C and D** — it is ranked on its own so it can be judged as a standalone
cheapest-possible move.

| # | Option | Axis | Cost | Fixes |
|---|---|---|---|---|
| 1 | **D** — Capture inside a report flow | Purpose | Medium | #3, and #1 for free |
| 2 | **C** — Entry point where the bug is | Placement | Small–medium | #2, and #1 |
| 3 | **A** — Reframe only | Copy | Tiny | #1 |
| 4 | **B** — Click-to-open capture menu | Affordance depth | Small | #1 partially |
| 5 | **F** — Retrospective evidence (no new capture) | Time / primitive | Medium, needs a spike | #2 and #3 |
| 6 | **E** — Reclaim the top bar | Presence | Tiny | nothing; honest about discovery |

---

### Option A — Reframe only: the same button, saying when to use it

**One-line idea.** Change the visible label from a mechanism ("Record") to a
motive ("Something wrong?"), keep one button, keep one action, no menu.

**What the person sees.** Top bar, left of Sign out:
`[ ⦿ Something wrong? ]` — pressing it starts a recording exactly as today. A
`title` on the button spells out the case: *"Show what the app did — records up
to 60 seconds of this window. Nothing is uploaded."* Under the narrow layout the
label shortens to `[ ⦿ Broken? ]` to protect the 390 px row.

**Why it might work.** It is the cheapest thing that could possibly work, and it
attacks the one cause we have direct evidence for. "Record" is a verb about the
tool; "Something wrong?" is a question about the *person's situation*, and a
question is a stronger prompt than a verb because it names the trigger condition.
Zero new surface, so nothing new to learn, and nothing new can go wrong.

**What it costs.** Copy plus tests. But note the part that is *not* free: **the
requirements doc must be amended.** `2026-12-07-session-recording-requirements.md:166`
freezes "A button labelled 'Record a video'", and Done-when 1 repeats it. And you
cannot dodge the amendment by keeping the old accessible name: a visible
"Something wrong?" with `aria-label="Record a video"` breaks **WCAG 2.5.3 (Label
in Name)**, because the accessible name must contain the visible text. So this is
a requirements amendment *and* a screen-reader-visible change, with the e2e
`getByRole('button', { name: 'Record a video' })` in `43-recording.spec.ts` (×2)
and `TopBar.test.tsx` (×2) to update. Still small. Not a one-liner.

**What it breaks or forecloses.** Nothing structurally — but it also fixes
nothing structural. It leaves #2 (timing) and #3 (purpose) exactly where they
are, and it *raises* the expectation: a button that promises "Something wrong?"
and then delivers a file in Downloads with no next step is a small broken
promise. Alone, this is a copy change pointed at a product problem.

---

### Option B — Click-to-open menu (Mighty's idea, with the hover removed)

**One-line idea.** One control in the top bar that opens a short menu of capture
paths, so the label can promise a motive while the menu carries the detail.

**What the person sees.** `[ ⦿ Something wrong? ▾ ]` left of Sign out. Click (or
Enter/Space) opens a panel below it:

```
  Show what happened
  ─────────────────────────────
  Record a video      15–60s, saved to Downloads. Never uploaded.
  Copy a report       Text only: version, page, last error.
  ─────────────────────────────
  Nothing here is uploaded. Nothing records until you choose.
```

Three items, not four — see the screenshot discussion at the end. The closing
line is not decoration; it is the product's core claim, in the one place a
person is deciding whether to trust the button.

**Why it might work.** It resolves the tension in Mighty's own diagnosis: the
label has to be short to fit a 52 px bar, but the explanation needs a sentence.
The menu gives the sentence a home. It also puts "Copy a report" next to the
recorder, which is the first step toward fixing #3 — the person who does *not*
want to record now has a cheaper exit than doing nothing.

**What it costs.** Small, and mostly already built. `ui/shell/SessionMarkMenu.tsx`
is the house's solved popover: `aria-haspopup`/`aria-expanded`, flip-up when
there is no room below, clamp when neither side fits, outside-`pointerdown` to
close, Escape restores focus, `role="group"` with plain buttons and Tab order
(deliberately **not** `role="menu"`, which would owe arrow-key roving focus).
Reuse that shape rather than inventing one. Add: the outside-click and Escape
tests, a 390 px open-position check, and a `RecorderButton` that is now a
group — which touches the frozen "immediately left of Sign out" DOM assertion in
`TopBar.test.tsx:79` (`record.nextElementSibling`).

**What it breaks or forecloses.** Two things worth naming.

- *It forecloses the honest one-click path.* Today, one press starts recording.
  With a menu it is two, and the second is inside the browser's picker anyway —
  so the real activation cost goes from "1 click + picker" to "1 click + 1 click
  + picker." For the ephemeral-jitter case (#2) that is moving in the wrong
  direction.
- *It invites scope creep with a privacy cliff.* A menu is a slot for more
  capabilities, and the obvious next capability (a screenshot that uploads) has
  a **different privacy posture**. See the last section. The menu is safe only
  if every item truthfully makes the same promise; the moment one does not, the
  menu is actively misleading.

---

### Option C — Put the door where the bug is, not in the top bar

**One-line idea.** Stop treating the top bar as the home for capture. Offer it in
the transcript — where the person is already looking when something goes wrong —
and let the top-bar button become a secondary, always-available fallback.

**What the person sees.** Nothing in the top bar changes at first. In the
transcript, two contextual placements:

1. **On a failed turn.** `FailureRow` already renders a card with actions
   (Continue, Send again). Add: `[ ⦿ Show this to the maintainers ]` — which
   starts a recording, with the failed turn's facts already captured as text.
   This is the highest-confidence placement in the app: the person is provably
   *on a bug*, at the moment it happened, cursor already there.
2. **At the tail of the transcript**, a quiet line under the last row while a
   reply is streaming or has just failed:
   `Something looked wrong? [ Show it ]` — `t-meta muted`, one line, disappears
   when the session is idle. This is the only place that catches *mid-stream*
   jitter, which is the motivating case.

Both are plain buttons in normal flow — no floating overlay, no positioning
logic, no z-index.

**Why it might work.** It answers the brief's own challenge: the person with a
bug is looking at the bug. Fitts's law says the cost is the distance; right now
it is the height of the window. It also fixes timing (#2) better than any copy
change, because the prompt appears while the evidence is still on screen, and it
does not ask the person to predict anything — it asks them to press a button that
just appeared *because* something went wrong.

**What it costs.** Small–medium, and cheap in risk. `FailureRow` already has an
actions row, so #1 is a button plus a callback. #2 needs a condition for "stream
is live or a turn just failed" — state the transcript already holds — and one
`t-meta` row with a test that it does not appear when idle. No new modal, no
overlay, no capture changes.

**What it breaks or forecloses.** Two honest costs.

- *It gives up on a *persistent* affordance.* The frozen requirement says the
  button is "in the top bar on every page." Keep it (Option A's label) or you
  need another amendment. So C is additive, not a replacement, unless Mighty
  wants to renegotiate the requirement. Adding *and* keeping both is more
  surface, not less.
- *Two doors is a smell if they diverge.* The top-bar one and the transcript one
  must be the same recorder and the same copy, or the product has two stories
  about the same feature. That is a code-review constraint, not a design one, but
  it is real.
- *The `FailureRow` placement only covers failures.* Jitter during a **successful*
  stream — the PR's actual motivating case — never produces a failed row, so
  placement #1 misses it and only #2 catches it.

---

### Option D — Capture is not the feature; the report is

**One-line idea.** Make the button "Report a problem," and let capture be *one
step inside that flow*, so the thing the person starts ends somewhere real
instead of in Downloads.

**What the person sees.** `[ ⚠ Report a problem ]` left of Sign out. It opens a
dialog — the existing `.scrim` + `.dialog` house shape from
`ui/setup/ReportDialog.tsx`, not a menu:

```
  Report a problem
  ────────────────────────────────────────────────
  What happened?
  [ jitter while a reply streams          ]        ← free text, prefilled from context

  Show it  (optional)
  [ ⦿ Record a short video ]  0:12 · nothing uploaded
  [ Copy a report ]           version + page + last error

  What leaves your machine
  The video saves to your Downloads and is never uploaded.
  The text goes to your clipboard. You choose where to paste it.
  ────────────────────────────────────────────────
                     [ Cancel ]  [ Copy report ]
```

The recorder runs *inside* the dialog, and the resulting file name and the report
text are shown together, so the person leaves with one bundle: a sentence they
wrote, a link to the session, and a file they can drag into wherever they are
already filing bugs. No upload. No new storage. The dialog copies; it never
sends.

**Why it might work.** It attacks the actual reason nobody clicks (#3) rather
than the label. It reframes the investment: today the button asks "do you want a
video?" (no), and this asks "do you want this fixed?" (yes). It also finally
gives `ReportDialog` a home outside onboarding, which is where the existing
concept always wanted to be. And it lets a person contribute something even if
they decline the video — "Copy a report" costs one click and is strictly better
than the nothing they do today, which raises the floor on the whole affordance.

**What it costs.** Medium. You are composing two existing things (recorder,
ReportDialog) under one shell, which means: a dialog that hosts a live recorder
(the recorder is currently top-bar-owned, and `RecorderProvider` is above the
router, so the state is reachable — but the *preview* is rendered by `TopBar`
and would need to be suppressed or re-parented while this dialog is open, or you
get a modal over a modal). The free-text field has no destination, so be honest
in the copy that it goes to the clipboard, not to Seal. And this is a bigger
requirements amendment than A — it changes the button's name *and* its job.

**What it breaks or forecloses.** It raises the stakes on the trust sentence,
which is good and also a trap: once the dialog says "nothing leaves your machine,"
any future button that uploads has to visibly contradict it. It also forecloses
the casual path — someone who just wants a file in Downloads now goes through a
form. Mitigation: the dialog is one step and the record action is inside it, but
it is not zero-friction, and the ephemeral-jitter case (#2) gets *worse*, not
better, because there is a form in the way.

---

### Option E — Reclaim the top bar: no persistent button at all

**One-line idea.** Take the button out of the top bar, make capture a documented
gesture plus a *learned* affordance that appears only when it is relevant.

**What the person sees.** No button. Instead:

- A keyboard shortcut, `Ctrl/Cmd+Shift+R`, in the house pattern (`useSessionKeys`
  already guards shortcuts against typing; `PerfPanel` already binds `Ctrl+Shift+P`
  the same way). The top bar's space is reclaimed for Health, Access and Sign out.
- **Earned discovery, once:** after a turn fails, or after a session's first
  transcript jitter, a single-line hint appears *in the transcript* — "Tip: ⌘⇧R
  records a short video of this window." Shown once per browser, dismissed
  permanently, stored in the existing browser store (`ports.sharedStore`, as
  `PerfPanel` keeps its toggle).

**Why it might work.** It is the only option that is honest about the trade: a
persistent top-bar button is one control competing with eight others for
attention, at the far end of the person's gaze, for a task they do once a month.
Removing it costs nothing that is being used today (the whole premise is that
nobody clicks it), and the saved space is real at 390 px. The "earned" hint is
shown at a moment when the person's context makes it meaningful — the classic
argument that teaching at the moment of relevance beats a permanent label.

**What it costs.** Tiny to build, and it makes one existing requirement a lie:
frozen Done-when 1 demands a button in the top bar on every page, in both
layouts. This option needs the most explicit sign-off of any, and the design doc
would need a real amendment rather than a copy change.

**What it breaks or forecloses.** It bets the whole feature on discovery-by-hint,
which is exactly the mechanism that has already failed once (nobody found a bare
"Record" button). A shortcut is invisible; a hint that appears after a failure is
invisible to anyone who never has a failure. **Discoverability goes down**, not
up. This option is worth having on the table mainly to make the cost of the
persistent button explicit: if Mighty believes the top bar is wrong, this is what
"wrong" buys, and it is not much.

---

### Option F — Retrospective evidence: capture what the app already knows

**One-line idea.** Stop asking the person to predict the bug. When they say
"that looked wrong," bundle the evidence the app **already has in memory** — no
`getDisplayMedia`, no picker, no permission prompt, nothing recorded.

**What the person sees.** `[ ⦿ That looked wrong ]` in the top bar (or better, in
the transcript per Option C). Pressing it opens no picker. It immediately opens a
dialog:

```
  Evidence from the last 30 seconds
  ────────────────────────────────────────────
  Session:  Fix the recorder cap            (link)
  Turn:     reply streaming, 4.2s in
  Frames:   14 slow frames (worst 240ms), rows re-measured 9 times
  Scroll:   jumped 64px at 12.4s
  Recent:   3 identical width recalculations in 200ms
  ────────────────────────────────────────────
  [ Copy report ]   [ Save snapshot … ]
```

The data is real: `core/perf/perf.ts` already samples the transcript, the stream,
requests and drawing, and `PerfPanel` already reports exactly this. The
transcript already holds the rows, the turn boundaries and the scroll
controller's history.

**Why it might work.** It is the only option that solves #2 (timing) properly:
it is **retrospective by construction**, so the bug does not have to be predicted
or reproduced. It is also the only option the **agent can actually read** — the
PR body states plainly that video reaches the model as a one-line file note,
while structured text is exactly what a model can use. And its privacy story is
*better* than video's, not weaker: it is the app's own telemetry, already in
memory, saved locally on request. There is no new capture capability at all.

**What it costs.** Medium, and it needs a **spike before it is a plan**: nobody
knows whether this data explains a visual jitter to a reader who did not see it.
If it does not, this is a very clever way to produce an unreadable table. That
question is cheap to answer — hand three real snapshots to a person who did not
see the bug and ask them to say what went wrong.

**What it breaks or forecloses.** It **cannot replace video**, and should not be
pitched as doing so: "the panel flickered" is sometimes only legible as motion,
and the number of frames cannot convey what the flicker looked like. It is a
different product — a diagnostic that may make the video unnecessary *for
maintainers*, while the video stays the artifact for *humans*. If Mighty wants
one button that does one thing, this is a second thing.

---

## Two questions, answered

### Q1. Hover-to-open, or click-to-open?

**Click to open. Do not open this menu on hover in the top bar.**

There is a strong temptation to say "the house already solved this" —
`SessionMarkMenu.tsx` opens on hover *and* click *and* focus, with no timer, and
its header comment explains the pointer-type gating in detail. **That precedent
does not transfer to the top bar,** and the reason is specific: the menu there
lives on a row in the session rail, where the pointer is already hunting for
rows, so a hover that opens a menu is a *useful* hover. The top bar is different
— the pointer crosses it in transit (to reach nav, Health, Sign out, or the
browser's own chrome), so a hover-opened menu would fire on the way past and
cover the page for someone who was aiming at something else. Accidental opens
are the failure mode, and in a 52 px bar with a full-width panel hanging off it,
each one costs a dismissal.

Note also what Mighty's phrasing implies: "hover opens a menu" is an
**additional** trigger, never the only one — a control with no click handler is
unreachable by keyboard (no focus target) and dead on touch (no hover). So the
real question is not "hover or click" but "is hover worth adding to click," and
in this location the answer is no.

**How the label still entices.** The label does the enticement, not the menu.
Three rules:

1. **The label must be a sentence about the person, readable at rest.** "Something
   wrong?" works with no interaction at all; the chevron only signals that there
   is more. A hover-to-reveal explanation would mean the explanation is invisible
   to keyboard and touch users, who are exactly the people most likely to be
   underserved already.
2. **`▾` on the control, `aria-haspopup="true"`, `aria-expanded` on the button.**
   The chevron is the *promise* of depth; that is what invites the click without
   requiring hover.
3. **The menu never holds the only copy of the why.** It holds detail. If it held
   the explanation, the feature would be undocumented at rest.

If hover is wanted anyway, the only defensible form is exactly `SessionMarkMenu`'s:
gate on `e.pointerType === 'mouse'`, scope to control *and* panel (not the
wrapper), no timer, and keep click working as the primary path. I would reject
even that in the top bar, and would rather re-test after Option D ships.

### Q2. Does a screenshot belong in the same menu as video?

**Yes to a screenshot path. No to putting it in the menu beside video as an
equivalent.** Two reasons, one of them the product's core claim.

**They are not the same capability, and the repo already proves it.** A still is
`getDisplayMedia` → one frame → canvas (`ImageCapture`/`drawImage`) → `Blob`:
no `MediaRecorder`, no timeslice, no 60 s cap, no preview, no playback. Cheap and
instant *relative to video*. And a screenshot the app takes itself **still opens
the browser's picker**, because `getDisplayMedia` is the only in-page way to see
the screen. Mighty's premise that a screenshot has "no permission prompt in most
cases" is true of the *paste* path and false of the capture path. Do not build a
design on the wrong half of that sentence.

**A screenshot path already exists, and it uploads.** `Attachments.onPaste`
(`ui/session/Attachments.tsx:67`) hands pasted image files to `tray.add`, which
uploads them through `core/attachments/tray.ts` — `IMAGE_TYPES` already includes
png/jpeg/webp/gif. So the honest state of the product is:

| | How it gets here | Leaves the machine? |
|---|---|---|
| Video | in-app `getDisplayMedia` | **No.** Type-enforced, lint-enforced |
| Screenshot | paste into the composer | **Yes** — uploaded via the tray |

Putting "take a screenshot" into the same menu, styled the same way, under the
same heading, would carry the video's "never leaves this machine" halo onto a
path that uploads. That is the single worst outcome available in this design
space, because it is not a bug, it is a **false privacy claim** on the product's
central one. So:

- The **screenshot path is paste**, and the fix is copy, not code: the menu's
  help text should *teach paste* ("Already have a screenshot? Paste it into the
  message box"), in its own place with its own promise. That costs nothing and
  reaches the agent, which video cannot.
- **Do not add an in-app screenshot that saves to Downloads** to sit beside the
  video. It would be a second no-upload capture path with a worse origin story
  than the existing paste, and two "save to Downloads" buttons that differ only
  in file type is a distinction nobody wants to learn at 2am.

**The uncomfortable asymmetry worth stating explicitly:** the artifact the
product built (video) is the one the **agent cannot see**, and the artifact the
agent can see (an image, via paste) is the one that uploads. If the goal is "the
maintainer or the model understands what broke," stills are the higher-value
path and video is the human-to-human artifact. That does not argue for building a
screenshot feature — it argues for **Option F** (structured telemetry the model
can read) and for teaching the paste path.

---

## Recommendation

**Build Option D, with A's copy, on B's click-to-open container — and no hover.**
Then C as the second increment.

**Why this order.** The label is the cheapest lever and it is genuinely broken,
so fix it (A) — but a label that promises "Something wrong?" and then hands you a
file in Downloads is a broken promise, so the label needs a destination. That is
D, and D is the only option that addresses the real reason nobody clicks: capture
today is a dead end. B's menu is the right *container* for D's first step,
because it is the smallest surface that lets a short label coexist with a
truthful sentence, and `SessionMarkMenu` means the hard parts are already solved.

**Do not** add the hover trigger. **Do not** add a screenshot to the menu.
**Do not** rewrite the recorder — it is the one piece of this that is finished.

**Confidence: moderate (≈65%).** I am confident about the diagnosis of #2 and #3
— they are visible in the code, not inferred. I am less confident that a report
dialog is the right product answer rather than a good-sounding one, because I do
not know where these reports actually go.

**What would change my mind:**

1. **If nobody reads the reports.** If video files are not something you or the
   maintainers will actually open, D collapses to A and I would recommend the
   copy change only, on the grounds that a richer flow feeding a dead letter is
   worse than a modest honest one.
2. **If bugs are usually noticed after the fact** (very likely for jitter). That
   makes F the highest-value option despite its spike, and pushes F above D —
   because D still asks the person to predict or reproduce.
3. **If the 30-second telemetry spike shows the data is legible to someone who
   did not see the bug.** Then F *is* the feature, video becomes the fallback for
   "the numbers don't show it," and the menu question mostly evaporates.
4. **If you want the top bar gone** for layout reasons at 390 px. Then E is not a
   discovery option but a layout decision, and it should be argued on that
   ground rather than on its discoverability, which is negative.

---

## Appendix — reuse map

Files an implementation would touch, so nobody estimates from scratch.

| Concern | Existing thing to reuse |
|---|---|
| Popover behaviour (click/focus/Escape/flip/clamp) | `ui/shell/SessionMarkMenu.tsx` |
| Modal shell, scrim, focus, Escape | `ui/setup/ReportDialog.tsx`, `ui/kit/useModal.ts` |
| Report text + "what is left out" copy | `core/setup/report.ts`, `ReportDialog.tsx` |
| Recorder state machine, cap, preview | `core/recording/recorder.ts` (unchanged) |
| One recorder per app, across layouts | `ui/recording/context.tsx` (`recorderFor`, `WeakMap` on `Ports`) |
| Failed-turn card with an actions row | `ui/session/FailureRow.tsx` |
| Perf samples for Option F | `core/perf/perf.ts`, `ui/perf/PerfPanel.tsx` |
| Shortcut guard against typing | `ui/shell/useSessionKeys.ts` (`typingIn`) |
| Keyboard shortcut precedent | `PerfPanel` (`Ctrl+Shift+P`) |
| Paste-an-image path (uploads) | `ui/session/Attachments.tsx:67`, `core/attachments/tray.ts` |
| Top-bar layout constraints | `styles/seal.css:180`, `styles/app.css:6-12` |
| Overflow assertions | `e2e/43-recording.spec.ts:123-150` |
