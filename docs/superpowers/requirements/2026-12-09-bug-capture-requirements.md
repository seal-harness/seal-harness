# Notice a bug, show it, report it — Requirements

**Status**: **Rev 3 — D1, D2, D3 and D10 settled by the operator on 2026-12-09.**
Four decisions remain open (D4a, D5, D6, D9); each carries my recommendation.
Not frozen until those are answered.
**Rev 3** adds D10: §6 carries **six** fields, and the last failure code is
deliberately excluded — "This is primarily a visual bug reporter."
**Date**: 2026-12-09
**Amends**: `2026-12-07-session-recording-requirements.md` (the button's label,
affordance, **the cap: 60 s → 120 s**, and what happens to a finished capture).
Where the two disagree, this document wins **once signed off**; until then the
2026-12-07 document is still the frozen baseline and PR #429 is still governed
by it.
**Scope**: the web app. CLI, TUI and chat channels stay out of scope.
**Predecessor**: brainstorm in `specs/2026-12-09-capture-affordance-brainstorm.md`
(its Options D + C + A are what this document turns into requirements).

---

## The problem this fixes

PR #429 shipped a recorder that works and that nobody uses, because nothing in
the app tells a person **when** to use it or **why**. The button is not the
feature. The feature is: *a person who has just noticed something wrong can turn
that into a report a maintainer can act on, without writing three paragraphs and
without leaking their secrets.*

## The constraint that shapes everything

**Nothing is captured ahead of time.** The person is not asked to predict a bug
and there is no always-on buffer, no rolling capture, no background screenshot,
no "we kept the last 30 seconds for you." The sequence is always:

> things are working → the person notices a problem → the person acts.

Every requirement below follows from that. It is the reason the control has to be
**discoverable while nothing is wrong**, which is a teaching problem, which is why
the hover panel is treated as documentation rather than decoration.

---

## User stories

### US1 — "The UI looks wrong, and it is still on screen"

The person sees something visibly broken and it is **still there**. A row is
misaligned, a value is wrong, a label is cut off. They want a picture, they want
to hide the one thing in the picture they should not share, they may want to
point at the thing that is wrong, and they want a bug report with that picture
in it.

This is the common case and the cheap one: capture a still, redact, annotate,
say one line about it, hand off to an issue.

### US2a — "The behaviour is wrong and it is still happening"

Something moves or repeats and is **still moving**: a panel jitters while a reply
streams, a row jumps as it arrives. A still cannot show it and a description
cannot do it justice. The person starts a recording, lets it run long enough to
show the behaviour, stops it, and reports.

### US2b — "The behaviour was wrong and it has stopped"

Same as US2a except the moment has passed. **This case cannot be solved by
cleverness.** The person has to already know the capability exists and has to
choose to reproduce the bug. So:

- the control's hover panel must be good enough to *teach* the capability to
  someone who is not currently experiencing a bug, and
- the flow must support **record → trigger → wait → stop**, which means the
  person is not describing a recording they already have; they are performing
  one, on purpose, having decided the report is worth it.

US2b is the story that justifies the whole document. If the control only worked
for people who already knew about it, it would be useless.

### What these stories do **not** include

- Reporting something that happened in a *different* session, on another day,
  from a machine that is not running the app now. There is nothing to capture.
- Reporting a bug in the CLI, the TUI, or a chat channel.
- Reporting anything the app did before the person pressed the control.

---

## Behaviour

### 1. The control

One control in the top bar, immediately left of Sign out, in both the wide and
narrow layouts — where the Record button is today.

- Its visible label names the **motive**, not the mechanism. Draft wording:
  **"Something wrong?"** with a `▾`. *(Decision D6.)*
- Opening it shows a small panel with **two options and two sentences of
  teaching**:

```
  Show what went wrong
  ──────────────────────────────────────────────
  Take a screenshot     Hide anything private, point at what is wrong.
  Record a short video  For movement or repeated behaviour.
  ──────────────────────────────────────────────
  Bug already gone? Record it and try to make it
  happen again.
  ──────────────────────────────────────────────
  Nothing is captured until you choose. Nothing is
  uploaded, and the report you file is public.
```

- The panel opens on **hover, click, or keyboard focus**. Hover is an addition;
  it is never the only way in. *(See Constraints §A1 — this is the requirement
  that makes US2b teachable on touch, where there is no hover.)*
- Those closing lines are **requirements, not copy suggestions** *(D7)*.
  "Bug already gone? Record it and try to make it happen again" is the entire
  answer to US2b. "Nothing is captured until you choose. Nothing is uploaded, and
  the report you file is public" is a factual claim that must remain true — and
  *public* is in it now because D2 removed the fork, so the panel is the first
  place a person can learn it, before they have captured anything. *(D9.)*

### 2. The screenshot path

1. Pressing **Take a screenshot** opens the browser's own picker, exactly as
   recording does. It captures **one frame** and opens the compose screen (§4)
   with that frame.
2. Before the compose screen opens, the frame is **re-encodable but unredacted**;
   the person is told plainly that they will see it before anything is saved or
   shared.
3. Redaction and annotation (§5), then the compose screen (§4), whose actions are
   **Save PNG**, **Copy image**, and the handoff in §4a.

### 3. The recording path

1. Pressing **Record a short video** starts a recording exactly as PR #429 does
   today: the browser picker, the red dot, the elapsed timer, and Stop.
2. The recording stops on Stop, on the browser's own end-sharing control, or at
   the cap. **The cap is 120 seconds** *(D1, settled 2026-12-09)*, with a visible
   countdown in the final 15 seconds so nobody is surprised mid-reproduction.
3. The **preview dialog is replaced** by the compose screen (§4) for this flow:
   the take plays back, and the person can add detail and proceed to a report.
   **Save** and **Discard** remain available inside it, so nobody who just wants
   the file loses that.
4. A video **cannot be redacted** (§5). The compose screen must say so, in one
   fixed sentence, *before* the person proceeds.
5. Annotation is **screenshot-only** in this document, and must never be
   described as making a video safe. Burning marks into a video needs a
   re-encode, which is out of scope (§ Out of scope). *(D4a.)*

### 4. The compose screen

One screen, reached from either path. It is a dialog, in the house `.scrim` +
`.dialog` shape (`ui/setup/ReportDialog.tsx`), with:

- **The capture**, with the screenshot's redaction tools when there is a
  screenshot, and playback when there is a video.
- **A one-line summary and a comment.** Two fields, not one. *(D3, settled
  2026-12-09.)* The **summary** becomes the issue title; the **comment** becomes
  the body. Both start empty and hold the person's own words. Neither is ever
  prefilled with generated prose. *(Constraints §A5.)*
- **What is included automatically** — a short, fixed, closed set of facts (§6),
  shown in full so nothing is attached in secret. An expandable card, the same
  shape as `ReportDialog`'s "This is exactly what will be copied."
- **Where this goes** — a visible one-line note, not a fork prompt. *(D2, settled
  2026-12-09: this tracker has no private reporting infrastructure and building
  one is out of scope.)* It says, in the template's own words, that the issue and
  anything attached are **public the moment it is filed**, and it links to the
  security contact already declared in `.github/ISSUE_TEMPLATE/config.yml` for
  anyone who now realises their capture is sensitive. It is a **note, not a
  gate**: one click is not spent choosing a branch.
- **The actions** — this is the part that must be drop-dead simple *(D3)*:
  **Copy summary and comment**, **Copy image**, **Save PNG / Save video**, and
  **Open the bug form**. See §4a for what "open the bug form" means here.
  **The app never submits anything and never uploads anything.**

### 4a. The handoff (D3, settled)

The requirement is "redact, annotate, comment, then open an issue" with no step
that makes a person think. Two facts constrain how that can be built, and both
are already true in this repository:

1. **`bug_report.yml` is a GitHub Issue *Form*.** Its body is a YAML schema with
   `textarea` fields and a `required` flag on each. **A form cannot be prefilled
   from a URL.** So "open the issue with everything filled in" is impossible
   against `bug_report.yml`, and no amount of UI work changes that.
2. **`config.yml` sets `blank_issues_enabled: true`.** A *blank* issue takes a
   prewritten body. So there is a path that does prefill — it just is not the
   bug form.

So the handoff is two buttons, and the person picks one. This is the only place
in the flow where a choice is unavoidable, and it is unavoidable because of the
form, not because of the design:

- **"Open a blank issue"** *(recommended, primary)* — opens
  `…/issues/new?title=<summary>&body=<assembled report>` with the summary as the
  title, the comment as the first paragraph, the automatic facts as an
  `## Automatic details` section, and a line telling the person to **drag the
  saved capture into the box** (a URL cannot carry a file). Needs no account
  change, no new GitHub configuration, and no server.
- **"Open the bug form"** — opens `…/issues/new?template=bug_report.yml` empty.
  The report text is **on the clipboard** at this point, so the person pastes
  into *What this costs you* / *Actual result*. Keeps the maintainers' triage
  shape, costs about four pastes.

**The URL carries the person's own words, so it must be treated as an egress.**
The summary and comment are URL-encoded into a query string that lands in browser
history and any proxy on the way. Therefore: the automatic facts must never
include anything the person has not read (§6), the URL is built only when the
person presses the button, and nothing is sent anywhere by the app itself. This
is a deliberate, visible trade for "drop-dead simple", and it is the reason §6's
closed set matters more now than it did before.

### 5. Redaction and annotation (screenshots only)

**Two different tools, never merged.** *(D4a — operator asked for annotation on
2026-12-09; this is the split I recommend keeping it safe.)*

**Redaction — the privacy tool:**

- **Opaque black rectangles**, drawn over the image. Nothing else. No arrows, no
  text, no blur, no crop.
- **Redaction must destroy pixels.** The exported PNG is re-encoded from a canvas
  with the rectangles composited in. Exporting the original image with an overlay
  drawn on top is a defect, not an implementation detail: it leaves the secret in
  the file behind a black box the person believes protects them.
- **Undo** for the last rectangle, and **Remove all**.
- Rectangles are never saved, stored, or sent anywhere. They exist in the dialog.

**Annotation — the communication tool:**

- **Boxes and arrows**, in one high-contrast colour, with a size the person does
  not have to choose. Purpose: point at the thing. Nothing else — no freehand, no
  text, no emoji, no colour picker, no sticker set. *(D4a: "briefly annotate"
  means point, not draw.)*
- **Undo**, and **Remove all**, shared with redaction's history so there is one
  undo story, not two.
- Composited into the exported PNG the same way, so what the person sees is what
  the maintainer gets.

**Both:**

- **Keyboard-complete.** A mark can be placed with the keyboard, and moved and
  resized with the arrow keys (with and without Shift). A mouse-only redaction
  tool is an accessibility defect; this is the tool people trust to protect them.
- **Annotation is never a privacy tool and must never be labelled as one.** An
  arrow is a highlight: it draws attention *to* the pixels underneath it. The
  screen must not let the two tools look interchangeable — different icons,
  different section, and redaction listed first.
- **Order matters in the copy, not the code.** A person who needs redaction must
  meet it before annotation, because the failure we are preventing is someone
  decorating a screenshot that still contains their key and filing it.
- **Video gets neither.** Annotation of a video needs a re-encode (§ Out of
  scope), and redaction of a video is not possible at all. The compose screen
  says so in one fixed sentence.

### 6. What is gathered automatically

**This is a visual bug reporter.** *(Operator, 2026-12-09: "This is primarily a
visual bug reporter.")* That sentence decides this section, and it is worth
stating because it is the test for any field proposed later: a field earns its
place only if it helps a maintainer understand **what the picture shows**. A
diagnostic that duplicates what the person can simply see in the capture does not
qualify.

A **closed set**, all of it shown on screen before the person proceeds:

| Field | Source | Note |
|---|---|---|
| Seal version, commit, system | `versionText()` in `core/setup/report.ts` | already regex-validated there |
| Page name | the route, **name only** | e.g. `session`. Never the query |
| Session id | the open session | already shown in the UI |
| Time | now, in UTC | the existing `utc()` helper |
| Browser and OS family | the user agent, reduced | name + major version only |
| Recording length and size | the recorder | only when there is a video |

**Six fields. The last failure code and its sentence are deliberately not
collected** *(D10, decided 2026-12-09)*. The earlier draft carried them because
`ReportDialog` — the setup-failure report — does. That reason does not transfer:
that dialog's entire content *is* a diagnostic code, whereas here the content is a
picture, and a code beside it is noise the person did not ask for and cannot
interpret. It also could not be sourced without new plumbing (the failure lives in
a transcript row, unreachable from the top bar), which is a second signal that it
belongs to a different reporter.

If a seventh field is ever proposed, apply the test at the top of this section
before adding it.

**Never included, and this needs to be enforced rather than intended:**

- The **session title.** Titles are user-authored or model-derived and can
  contain anything, including secrets. This is the single most tempting field to
  add and it must not be.
- The **URL query.** The app deliberately keeps host paths out of logs by putting
  them in the query (`/files?path=/home/…`, `core/routes.ts`) — so a copied URL
  is a copied host path.
- Any host path, file name, provider name the person typed, transcript content,
  attachment name, model name, or secret.
- An unfiltered user-agent string.

---

## Constraints

### A1 — Accessibility (not negotiable, and it is what makes US2b work)

- Hover is an **addition** to click and focus, never the only path. The panel
  must open on click, and on keyboard focus, and Escape must close it and return
  focus. `ui/shell/SessionMarkMenu.tsx` is the house's solved version of exactly
  this, including the `pointerType === 'mouse'` gate that stops a tap from
  opening and immediately closing it.
- The control has a stable accessible name; `aria-haspopup` and `aria-expanded`
  describe the panel.
- Every step of both flows — open, choose, capture, redact, write, copy, save,
  close — is completable with the keyboard alone.
- Nothing in the flow is hover-only, drag-only, or motion-only.

### A2 — Nothing is captured or transmitted implicitly

- No request carrying capture bytes is ever made. The existing lint overrides
  (`frontend/oxlint.config.ts:108-141`) cover `core/recording/**`,
  `ui/recording/**` and `ui/platform/recordingDevice.ts`; **the compose screen
  must be added to that set**, because it is now the component that holds the
  bytes. *(Decision D5.)*
- The recorder's "cannot reach the network" **type** must survive: `createRecorder`
  keeps receiving a clock and a writer, not `Ports`.
- The app does not open the issue form with the report **prefilled in the URL**.
  A query string is written to browser history and to any proxy on the way; the
  text is copied to the clipboard and pasted by the person instead.
- No account, no token, no GitHub login, no telemetry.

### A3 — Public means public

- The compose screen must state, in the operator's own template words, that a
  filed issue and everything attached to it are visible to anyone immediately.
- That statement must be **visible at rest** — not behind an expander, not below
  the buttons, not inside the "automatic details" card. *(D9: with no fork, this
  one sentence is the only guard left, so it is load-bearing.)*
- The link to the security contact in `.github/ISSUE_TEMPLATE/config.yml` must be
  present beside it, so a person who realises mid-flow that their capture is
  sensitive has somewhere to go other than the public form.
- The warning must not be dismissible and must not be a tooltip. A tooltip is a
  hover-only affordance, which §A1 already forbids for anything that matters.
- The word "upload" must not appear anywhere near a capture in a way that implies
  the app does it. It does not.

### A4 — Layout

- The control and its panel must not overflow the top bar at 390 px.
  `e2e/43-recording.spec.ts:123-150` asserts nothing in `.topbar *` ends past
  `clientWidth`, and `.topbar` is a `height:52px` flex row with no wrap
  (`styles/seal.css:180`). The panel is fixed-positioned below the bar, so it is
  outside that assertion's scope — which means **the panel needs its own 390 px
  check**, not that it is covered.

### A5 — Human authorship

CONTRIBUTING's rule is that issues are human-authored and human-vouched. The app
therefore generates **facts only** — the table in §6 — and never prose, never an
impact statement, never steps to reproduce. The summary and comment both start
empty. The person writes the issue; the app assembles the boring parts.

Note the tension §4a creates and accept it deliberately: prefilling a *blank*
issue's body is fine under this rule **because every prefilled byte is either the
person's own words or a fact from §6 that they have read on screen.** The moment
anything generated — a suggested summary, an inferred step list — is put in that
URL, this rule is broken. That is a hard line, not a preference.

---

## Decisions

### Settled by the operator, 2026-12-09

**D1 — The recording cap: 120 s.** *(Settled: "raise the cap sounds good".)*
US2b is *start recording → trigger → wait → stop*, and 60 s routinely lands
mid-reproduction. Carries a visible countdown in the final 15 s. This amends the
frozen 60 s in `2026-12-07-…`: `MAX_RECORDING_MS` (`core/recording/recorder.ts:36`)
becomes `120_000`, and its cap tests (`recorder.test.ts:76-118`) follow.

**D2 — No fork. A public-issue note, pointing at the existing security contact.**
*(Settled: the fork is reasonable, but there is no private reporting
infrastructure and building one is out of scope.)* So §4 keeps the warning — in
the template's own words — and links to the contact already declared in
`.github/ISSUE_TEMPLATE/config.yml`. **My earlier recommendation (a two-way fork
that suppressed the public link) is withdrawn — not because it was wrong in
principle, but because a fork that leads to nothing is worse than an honest note
that leads to the real channel.** The safety now rests entirely on the person
reading one sentence, so **that sentence is a requirement, not copy** *(D9)*.

**D3 — Annotate and comment, then hand off to an issue.** *(Settled: "drop-dead
simple way to redact and briefly annotate and comment, then open an issue".)*
Implemented as §4 + §4a: summary field, comment field, redaction, annotation,
one primary handoff that opens a **blank issue with title and body prefilled**,
and a secondary that opens the bug form for people who want the triage shape.
**Still no submission from the app** — the handoff is a URL, which is an egress
carrying the person's own words *(§4a)*.

### Open — each with my recommendation

**D4a — How much annotation? (new, from D3.)**
You asked for annotation; I had recommended against it. I think you are right and
I was wrong about the reason: "point at the thing" is genuinely part of making a
report actionable, and a maintainer reading a screenshot benefits from an arrow
as much as the person writing the report does. My old objection was that
annotation competes with redaction for the person's attention.
**Recommend: keep them as two visually distinct tools (boxes + arrows only, one
colour, fixed size, shared undo) and put redaction first on the screen.** Scope
stays capped on purpose: every extra drawing affordance is another thing to
learn. Text labels are the one addition I would consider later, because "this
should say 0" is a real thing to convey.

**D5 — Do the captured bytes enter the compose screen?**
**Recommend: yes, and the compose screen joins the recording lint override set.**
The alternative (bytes go straight to Downloads and never enter the UI) is tidier
but forbids showing the person what they captured before they report it, which
kills redaction and annotation and makes the whole flow untrustworthy. The cost
is real: a component that holds the bytes now also sits next to code that opens
links, so the override must be explicit and the "no request with these bytes"
test must cover it.

**D6 — The visible label.**
The frozen requirement says the button is labelled "Record a video", and the
visible text cannot simply diverge from the accessible name — that breaks WCAG
2.5.3 (Label in Name). So this is an amendment either way.
**Recommend: visible "Something wrong?" + `▾`**, accessible name
"Something wrong? — show what went wrong". It names the situation rather than the
tool, which is the entire discoverability fix. At 390 px it may need to shorten;
the panel carries the detail regardless.

**D9 — Where does the "this will be public" warning live, now that there is no
fork? (new, from D2.)**
**Recommend: a persistent line in the compose screen, visible without expanding
anything, and the same sentence in the panel's teaching lines.** With no fork,
this sentence is the only thing standing between a vault screenshot and a public
issue. It must not be collapsible, must not live inside the "automatic details"
expander, and must appear *before* the summary field, not after the buttons.

**D7 — Exact wording of the two teaching lines.** *(Still open.)*
**Recommend shipping the two lines in §1 as written**, and treating them as
requirements. They are the only thing on screen that answers US2b, and they are
the only place the privacy claim is made before a person commits. If they get
shortened for layout during implementation, US2b quietly stops working.

**D8 — Does a second door go in the transcript (failed turns)?** *(Still open,
unchanged.)*
**Recommend: not in v1.** `FailureRow` already has an actions row, and a "show
this to the maintainers" button there is the highest-confidence placement in the
app — but you asked for a top-bar affordance, it is additive work, and it is the
one place where a second door could drift from the first. Revisit once the
top-bar flow has been used by a real person.

**D10 — Does the report carry the last failure code and its sentence?**
*(Settled 2026-12-09: **no** — "Last failure code is unnecessary. This is
primarily a visual bug reporter.")*
Removed from §6, which now has six fields. The reason is recorded there and the
general rule with it: a field earns its place only if it helps a maintainer
understand what the picture shows. This also settles the plan's open question
(Q1) in favour of dropping it, so no store, no transcript plumbing, and half a
unit saved.

---

### Still open

**D5 — Does the captured bytes enter the compose screen?**
**Recommend: yes, and the compose screen joins the recording lint override set.**
The alternative (bytes go straight to Downloads and never enter the UI) is tidier
but forbids showing the person what they captured before they report it, which
kills redaction and makes the whole flow untrustworthy. The cost is real: a
component that holds the bytes now also sits next to code that opens links, so
the override must be explicit and the "no request with these bytes" test must
cover it.

**D6 — The visible label.**
The frozen requirement says the button is labelled "Record a video", and the
visible text cannot simply diverge from the accessible name — that breaks WCAG
2.5.3 (Label in Name). So this is an amendment either way.
**Recommend: visible "Something wrong?" + `▾`**, accessible name
"Something wrong? — show what went wrong". It names the situation rather than the
tool, which is the entire discoverability fix. At 390 px it may need to shorten;
the panel carries the detail regardless.

**D7 — Exact wording of the two teaching lines.**
**Recommend shipping the two lines in §1 as written**, and treating them as
requirements. They are the only thing on screen that answers US2b, and they are
the only place the privacy claim is made before a person commits. If they get
shortened for layout during implementation, US2b quietly stops working.

**D8 — Does a second door go in the transcript (failed turns)?**
**Recommend: not in v1.** `FailureRow` already has an actions row and a "show
this to the maintainers" button there is the highest-confidence placement in the
app — but you asked for a top-bar affordance, it is additive work, and it is the
one place where a second door could drift from the first. Revisit once the top-bar
flow has been used by a real person.

---

## Out of scope

- **Anything pre-emptive.** No background capture, no rolling buffer, no
  automatic screenshot on error, no crash-triggered capture. Ever, in this
  document.
- **Sending, filing, or uploading anything from the app.** Including a
  "submit" button.
- **Attaching a capture to a chat message or a session.** The composer's
  paste-an-image path already uploads to the model and is unchanged; this
  document does not connect to it. *(See Notes — the two paths must not be
  confused in copy.)*
- **Redacting video.** Impossible without re-encoding, which is out of scope, and
  frame-grab-then-redact is a different feature.
- **Annotating video.** Same re-encode problem. *(Annotation of a **screenshot**
  is in scope — §5.)*
- **Freehand drawing, text labels, emoji, colour choice, cropping, blur.** Boxes
  and arrows only. *(D4a.)*
- **Editing the captured PNG beyond redaction rectangles and annotations.**
- **Audio.** Never requested, still.
- **A private vulnerability-reporting endpoint, and any change to the issue
  templates.** There is no such infrastructure and building one is out of scope
  *(D2)*; the app points at the contact already declared in
  `.github/ISSUE_TEMPLATE/config.yml` and does not invent one.
- **Turning `bug_report.yml` into something prefillsable.** It is an Issue Form
  and cannot take a body from a URL; §4a routes around it via blank issues
  instead of changing the maintainers' triage template.
- **Reports about sessions not currently open**, and reports from the CLI/TUI.

---

## Done when

1. A control labelled for the motive sits in the top bar left of Sign out in both
   layouts; its panel opens on hover, **click**, and keyboard focus, and closes on
   Escape with focus returned.
2. The panel offers both capture paths and carries both teaching lines verbatim.
3. **Screenshot:** pressing it captures one frame and opens the compose screen
   with it; a redaction rectangle changes the exported PNG's pixels, proven by
   decoding the exported bytes and asserting the region is opaque black —
   **not** by asserting a rectangle was drawn.
4. **Video:** pressing it records with the existing picker, dot, timer and Stop,
   reaches the compose screen, and still offers Save and Discard.
5. **The cap is 120 s**, the countdown appears in the final 15 s, and the
   recorder's cap tests use the new constant *(D1)*.
6. The compose screen shows the exact automatic facts from §6 and **no other
   field** — a test asserts the report text does not contain the session title,
   any URL query, any host path, or the raw user agent; **and** that the fields
   are exactly §6's six, so a seventh cannot appear unnoticed *(D10: the failure
   code is one of the things that must not)*.
7. The "this will be public" note is **visible without expanding anything** and
   appears before the summary field *(D9)*; the security contact link points at
   the URL declared in `.github/ISSUE_TEMPLATE/config.yml`.
8. Redaction and annotation are visibly distinct tools, redaction is listed
   first, and neither is labelled as the other. Both are composited into the
   **exported** PNG: bytes are decoded and both the opaque-black region and the
   mark are asserted present in the file.
9. **No request carries capture bytes:** the existing zero-request assertions
   extend to the compose screen.
10. **The handoff works against the real tracker.** The primary button opens a
    blank issue whose title is the summary and whose body holds the comment plus
    the §6 facts; the secondary opens `bug_report.yml` **empty**, proving the app
    did not attempt to prefill a form. A test asserts the URL is built only on
    the press, and that no field outside §6 appears in it.
11. The whole flow — open, choose, capture, redact, annotate, type, hand off,
    save, close — is completed in a keyboard-only test.
12. The 390 px check passes with the panel **open**, not just closed.
13. On a plain `http://` address both paths explain themselves and start nothing.
14. A human has captured a real screenshot, redacted it, and verified the shared
    file does not show what was redacted; and recorded a real reproduction,
    stopped it, and saved it. Both by hand.

---

## Notes for design (facts, not requirements)

- **The picker is the friction in US2b.** The person must pick *this* window
  before they can trigger the bug, and they will sometimes pick the whole screen.
  A `preferCurrentTab: true` hint (Chromium-only, and only a hint) and a line in
  the panel — "pick this window" — are cheap. Do not rely on either.
- **A screenshot does not avoid the picker.** `getDisplayMedia` is the only
  in-page way to see the screen, so "Take a screenshot" opens the same picker and
  needs the same secure context. The OS screenshot tool is genuinely better at
  capturing; the app's value-add here is the redaction step and the assembled
  report, not the capture. Say so in the design, and keep the existing
  paste-an-image path working as the fast route for people who already have a
  PNG.
- **`ReportDialog` is nearly the compose screen already** — it has the "this is
  exactly what will be copied", the `leftOut` sentence, the clipboard-refusal
  fallback with a selected textarea, and the fixed-words discipline. Read it
  first; the delta is the capture pane, the redaction/annotation canvas, the
  summary and comment fields, and the URL handoff.
- **`copyText` handles the clipboard-refused case** by selecting a textarea and
  asking the person to press Ctrl-C. Image copy has no such fallback, so
  **Save PNG must be the primary action and Copy image the convenience** — the
  opposite of the text path's emphasis.
- **Prefilling a blank issue has a length limit, and GitHub does not document
  it.** It rejects an over-long `body` in `/issues/new?...` with an HTML error
  page and no message naming the limit. A long comment plus §6's facts can
  plausibly reach it, so the design must truncate deliberately, say what was
  truncated, and keep the full text on the clipboard as the fallback. Do not
  discover this in QA.
- **`preferCurrentTab` is Chromium-only** and is a hint, not a constraint;
  Firefox and WebKit ignore it. Treat it as an optimisation and keep the panel's
  "pick this window" line as the real mitigation.
- **`config.yml`'s `blank_issues_enabled: true` is load-bearing for §4a.** If it
  is ever set to false, the primary handoff button stops working and the flow
  falls back to copy-and-paste. Worth a comment in the design.
- **The preview is currently rendered by `TopBar`**; the compose screen replaces
  it in this flow, so the two must not both be open (modal over modal).
- **The recorder is finished.** `core/recording/recorder.ts` needs at most a
  `keep`-instead-of-`save` path so the bytes survive into the compose screen;
  the state machine, cap, timeslice, deadline and track cleanup are not to be
  rewritten.
- **The two image paths are not the same and copy must not blur them:** this
  flow's image is **saved or copied locally, never uploaded**; the composer's
  pasted image is **uploaded to the model**. Same-looking picture, opposite
  destination. That distinction belongs in the words on screen.
