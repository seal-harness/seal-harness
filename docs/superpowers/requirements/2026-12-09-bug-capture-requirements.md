# Notice a bug, show it, report it — Requirements

**Status**: **DRAFT for operator sign-off.** Not frozen. Every item marked
*Decision* needs your call; each carries my recommendation.
**Date**: 2026-12-09
**Amends**: `2026-12-07-session-recording-requirements.md` (the button's label,
affordance, the 60-second cap, and what happens to a finished capture). Where the
two disagree, this document wins **once signed off**; until then the 2026-12-07
document is still the frozen baseline and PR #429 is still governed by it.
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
to hide the one thing in the picture they should not share, and they want a bug
report with that picture in it.

This is the common case and the cheap one: capture a still, redact, report.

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
- Opening it shows a small panel with **two options and one sentence of
  teaching**:

```
  Show what went wrong
  ──────────────────────────────────────────────
  Take a screenshot     Hide anything private, then report.
  Record a short video  For movement or repeated behaviour.
  ──────────────────────────────────────────────
  Bug already gone? Record it and try to make it
  happen again.
  ──────────────────────────────────────────────
  Nothing is captured until you choose. Nothing is
  uploaded.
```

- The panel opens on **hover, click, or keyboard focus**. Hover is an addition;
  it is never the only way in. *(See Constraints §A1 — this is the requirement
  that makes US2b teachable on touch, where there is no hover.)*
- The last two lines are **requirements, not copy suggestions**. "Bug already
  gone? Record it and try to make it happen again" is the entire answer to US2b
  and must survive copy edits. "Nothing is captured until you choose. Nothing is
  uploaded" is a factual claim that must remain true. *(Decision D7: exact
  wording.)*

### 2. The screenshot path

1. Pressing **Take a screenshot** opens the browser's own picker, exactly as
   recording does. It captures **one frame** and opens the compose screen (§4)
   with that frame.
2. Before the compose screen opens, the frame is **re-encodable but unredacted**;
   the person is told plainly that they will see it before anything is saved or
   shared.
3. Redaction (§5). Then the compose screen offers: **Save PNG**, **Copy image**,
   and **Copy report**.

### 3. The recording path

1. Pressing **Record a short video** starts a recording exactly as PR #429 does
   today: the browser picker, the red dot, the elapsed timer, and Stop.
2. The recording stops on Stop, on the browser's own end-sharing control, or at
   the cap. *(Decision D1 — the cap.)*
3. The **preview dialog is replaced** by the compose screen (§4) for this flow:
   the take plays back, and the person can add detail and proceed to a report.
   **Save** and **Discard** remain available inside it, so nobody who just wants
   the file loses that.
4. A video **cannot be redacted** (§5). The compose screen must say so, in one
   fixed sentence, *before* the person proceeds.

### 4. The compose screen

One screen, reached from either path. It is a dialog, in the house `.scrim` +
`.dialog` shape (`ui/setup/ReportDialog.tsx`), with:

- **The capture**, with the screenshot's redaction tools when there is a
  screenshot, and playback when there is a video.
- **What happened?** — free text, empty, the person's own words. Never prefilled
  with generated prose. *(See Constraints §A5.)*
- **What is included automatically** — a short, fixed, closed set of facts (§6),
  shown in full so nothing is attached in secret. An expandable card, the same
  shape as `ReportDialog`'s "This is exactly what will be copied."
- **Where this goes** — a two-way fork. *(Decision D2 — this is the one I most
  want your call on.)*
  - **Something looks wrong** → the public tracker. Warns, in the template's own
    words, that the issue and anything attached are **public the moment it is
    filed.**
  - **This might be a security problem** → does **not** offer a public link and
    does **not** offer to attach anything. Explains that a public issue is the
    wrong place for it and points at the private channel CONTRIBUTING describes.
- **The actions**: **Copy report**, **Save** the capture, and a link that opens
  the bug form. **The app never submits anything and never uploads anything.**
  *(Decision D3.)*

### 5. Redaction (screenshots only)

- Tools: **opaque black rectangles**, drawn over the image. Nothing else. No
  arrows, no text, no blur, no crop. *(Decision D4.)*
- **Redaction must destroy pixels.** The exported PNG is re-encoded from a canvas
  with the rectangles composited in. Exporting the original image with an overlay
  drawn on top is a defect, not an implementation detail: it leaves the secret in
  the file behind a black box the person believes protects them.
- **Undo** for the last rectangle, and **Remove all**.
- **Keyboard-complete**: a rectangle can be drawn with the keyboard, and moved and
  resized with the arrow keys (with and without Shift). A mouse-only redaction
  tool is an accessibility defect, and it is the tool people trust to protect
  them.
- Rectangles are never saved, stored, or sent anywhere. They exist in the dialog.

### 6. What is gathered automatically

A **closed set**, all of it shown on screen before the person proceeds:

| Field | Source | Note |
|---|---|---|
| Seal version, commit, system | `versionText()` in `core/setup/report.ts` | already regex-validated there |
| Page name | the route, **name only** | e.g. `session`. Never the query |
| Session id | the open session | already shown in the UI |
| Time | now, in UTC | the existing `utc()` helper |
| Last failure code and its sentence | the failed turn, if any | fixed words, as `ReportDialog` already does |
| Browser and OS family | the user agent, reduced | name + major version only |
| Recording length and size | the recorder | only when there is a video |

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
- The security fork (§4) must be present and must not be the quiet default that
  gets skipped.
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
impact statement, never steps to reproduce. "What happened?" starts empty. The
person writes the issue; the app assembles the boring parts.

---

## Decisions needing your sign-off

Each with my recommendation. This is the review surface — the rest of the
document follows from these.

**D1 — The recording cap: keep 60 s, or raise it?**
US2b is *start recording → trigger → wait → stop*. A streaming reply can easily
take 40 s to reach the bit that matters, and if the cap lands mid-reproduction the
person loses the take and has to do it again. **Recommend: raise to 120 s**, with
a visible countdown in the last 15 s so nobody is surprised. Cost: an amendment to
the frozen 60 s, and a re-check that a longer take does not hit memory limits on a
phone. If you would rather not touch it, 60 s is survivable — but it is the
requirement most likely to make US2b fail in practice.

**D2 — What happens when the capture might show a security problem?**
`bug_report.yml` opens with *"Do not report a security vulnerability in a public
issue"*, and PR #429 admits this feature "captures vault contents on screen if a
person records the Settings › Secrets page." A single "Open a bug report" button
is therefore a machine for turning a private vulnerability into a public one.
**Recommend: the two-way fork in §4** — "Something looks wrong" (public) and "This
might be a security problem" (private channel, no attachment, no public link).
This is the most important decision in the document.

**D3 — Does the app submit the report, or hand it over?**
**Recommend: hand it over.** Copy the report text, save the capture, open the bug
form empty. Reasons: it keeps the no-network property that PR #429 went to
trouble to make a *type*; it keeps the issue human-authored as CONTRIBUTING
requires; and it means a person can read every byte before it goes anywhere.
The alternative — a POST from the app — needs a token, an endpoint, a retry
policy, and an exception to the lint rules. Not worth it for v1.

**D4 — How much of a redaction editor?**
**Recommend: opaque rectangles, undo, remove-all, keyboard-complete. Nothing
else.** Arrows and text annotations are a different feature, invite a drawing-app
rabbit hole, and — more to the point — every extra tool is another thing a person
might use instead of the black box that actually protects them. Crop can come
later; it is not a privacy tool.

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
- **Annotations** (arrows, text, highlights), cropping, blur.
- **Editing the captured PNG beyond redaction rectangles.**
- **Audio.** Never requested, still.
- **A private vulnerability-reporting endpoint.** CONTRIBUTING says none exists
  yet; the app points at the documented channel and does not invent one.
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
5. The compose screen shows the exact automatic facts from §6 and
   **no other field** — a test asserts the report text does not contain the
   session title, any URL query, any host path, or the raw user agent.
6. The security fork exists; choosing it offers no public link and no attachment.
7. **No request carries capture bytes:** the existing zero-request assertions
   extend to the compose screen, and opening the bug form opens it with an empty
   body.
8. The whole flow — open, choose, capture, redact, type, copy, save, close — is
   completed in a keyboard-only test.
9. The 390 px check passes with the panel **open**, not just closed.
10. On a plain `http://` address both paths explain themselves and start nothing.
11. A human has captured a real screenshot, redacted it, and verified the shared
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
  first; the delta is the capture pane, the redaction canvas and the fork.
- **`copyText` handles the clipboard-refused case** by selecting a textarea and
  asking the person to press Ctrl-C. Image copy has no such fallback, so
  **Save PNG must be the primary action and Copy image the convenience** — the
  opposite of the text path's emphasis.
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
