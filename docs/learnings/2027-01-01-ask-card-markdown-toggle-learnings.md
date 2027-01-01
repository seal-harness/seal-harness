# Ask card: formatted question with a Rendered / Raw switch — Learnings

**Branch** `web/ask-card-markdown-toggle` · **Date** 2027-01-01

The ASK_HUMAN card showed the agent's question as one raw `t-body` line, so a
question the model wrote as Markdown (lists, bold, a table) arrived with its
markers showing. It is now drawn with the transcript's own `Markdown` view,
with two chips (Rendered / Raw) to look at the text as written, in the file
view's Rendered / Source idiom.

## 1. A control that cannot change anything is noise on the dock card

The card sits in the dock above the message box, outside the scrolling part of
the page, so every pixel it takes is a pixel the transcript cannot have — the
whole reason `AskHead` folds it. A Rendered / Raw switch on every question would
have cost a row for questions that format to themselves (most of them: a
one-line plain question).

So the switch is shown only when the two views would actually read differently.
That decision is a **pure predicate in core**, `formatsMarkdown(text)` in
`core/markdown/parse.ts`: parse the text; it differs when there is more than one
block, or a block that is not a paragraph (heading, list, table, fence, quote,
rule), or a paragraph with any non-text inline node (emphasis, code span, link,
hard break), or a paragraph whose reading differs from the trimmed source
(soft-wrapped lines joined). The parser is the authority — no second set of
regexes to drift from it.

A test for the negative case has to be careful: `Deploy to *staging*? No, to
staging*` *is* emphasis (the first two asterisks close each other), so it is not
a "no markers" example. `Is 2 * 3 = 6 still true?` is.

## 2. Where the switch lives, and what it must not do

- **In the header** (`AskHead`'s new `extra` slot), beside the fold control —
  not at the top of the card body. The first version put it in the body as a
  right-aligned row of its own, and that cost the dock one more 32 px row on a
  card that already folds itself away for lack of room. Header controls are
  already where the card's own actions live. The slot is `undefined` for an
  approval (no switch) so its header DOM is exactly as before.
- The switch is shown only while the card is **open**: folded, the question is
  not on the page for it to change, and a third control beside the summary and
  the chevron only crowds the one-line header.
- The header's title now shares its line with up to two 32 px controls (the
  switch and the fold), so at narrow widths (420 px) it wraps to two or three
  lines and the header grows from 56 to 96 px. That is the same wrap the
  approval header already takes at that width (72 px); there is no horizontal
  overflow. Widths of 600 px and up are unchanged at one line.
- Held in `AskCard`'s state, like the half-typed answer — folding the card takes
  the field out of the page, and the view choice must survive that.
- Not drawn on a `phase: 'closed'` card, whose rule is "says only that, in one
  line, and carries no control to press" (the existing fold rule, and an
  existing test asserts `card.querySelector('button')` is null there).
- Never on an approval card: its input is JSON, shown as the gateway sent it in
  a `<pre>`; a Markdown switch over that is wrong.
- `aria-pressed` chips inside `role="group" aria-label="Show the question as"` —
  the same pattern as `FileView`'s Rendered / Source and `DetailControl`.
- The raw view keeps `whiteSpace: pre-wrap` + `overflowWrap: anywhere` (what the
  old `t-body` div effectively had through the card's own copy) so its own line
  breaks and long lines stay inside the card.

## 3. e2e: the fake gateway's default model trips the context-window prompt

On `main` today, most of `03-new-app.spec.ts` (and `22-composer`) **fail before
the question card appears**: the setup leaves the session on `llama3.2`
(8192-token window, `Providers/ContextWindow.hs`), and the current prompt is
large enough that the turn asks the *context-window choice* question instead
of showing the card. The card in the failure snapshot reads "This conversation
is too large for the model's context window." — a 4th chip (Compact /
Automatic handoff / Manual handoff) that these specs predate.

Proved pre-existing with `git stash` + rebuild + rerun on the base commit: the
same test fails the same way. **Not fixed here** (out of scope; the spec fixture
is what needs changing).

Workaround for a new spec that wants a real question card: start the session on
the stand-in model (`{ provider: 'ollama', model: FAKE_MODEL }`, as
`10-same-facts.spec.ts` does), whose fake token counts are 10 + 20 so the
window prompt never fires. `08-providers.spec.ts` does the same through the
OpenAI-compatible mock.

## 4. Verifying a UI change without the pixel gate

The visual check cannot run on darwin (`scene.ts` reads
`reference/${process.platform}`; only `reference/linux` exists), and this
change is inside the dock, which the visual scenes do **not** cover
(`WorkQuestions` is a design reference with no scene using it).

What did run and is worth reusing:

- `npm run test:browser -- src/ui/session/AskCard.browser.test.tsx` — the real
  `seal.css` + `app.css` in Chromium/WebKit, measuring the chips' 32 px height
  and that the card does not overflow horizontally.
- A throwaway `*.visual.ts` + config that calls `serve()` from
  `e2e/visual/serve.ts` with the `cacheSession` fixtures and reads
  `getBoundingClientRect()` on the card parts. That prints real geometry from
  the real built app with no gateway at all, in ~1 s. Delete it after use.
- The e2e spec run against a real gateway (`SEAL_BIN=$(cabal list-bin exe:seal)`).
