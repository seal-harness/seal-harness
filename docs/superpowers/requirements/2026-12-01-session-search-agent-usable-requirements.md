# Agent-usable session search — Requirements

**Status**: approved 2026-12-01 — operator accepted all five flagged defaults;
each is recorded under "Decisions taken" below.
**Branch**: `session-search/agent-usable-requirements`
**Scope**: the session-search capability, reachable from a chat channel through the agent (no new `/`-command).

> **What this document is.** The operator's review surface: the complete
> user-facing behaviour of the feature, and nothing else. ~2 minutes to review.
> Everything about *how* it works belongs in the design.

---

## Behaviour

Search happens **through the agent**, not through a new slash command. A person
asks in words; the agent turns that into a `SESSION_MANAGE action=search` call
and replies in chat. The agent — not the person — manages the search options,
because choosing them well is the hard part and the agent can do it from the
conversation.

The opcode accepts these options (the agent sets them; the person never types
them):

```
action=search
  query             text to find                                   (required)
  from              user | assistant | any                         (default: any)
  sessions          [session ids] — restrict to these
  repo              substring match on the session's repo URL
  channel           cli | web | telegram | signal
  agent             agent def id bound to the session
  since             date — sessions active on/after
  before            date — sessions active on/before
  archived          active | archived | both                       (default: active)
  include_children  include sub-agent transcripts                  (default: false)
  limit             max result rows                                (default: 20, max: 50)
```

Each result row must be **locatable**: enough information to jump straight to
the matching message's surroundings with `SESSION_MANAGE action=get`.
At most **3** snippets are shown per session, alongside the session's **true
total hit count** across the whole transcript.

```
<session-id> | <provider>/<model> | <description> | last active: <when>
  hits: <true count across the whole session>
  #<message-index> [user] <readable snippet>
  #<message-index> [user] <readable snippet>
```

`from: user` means **text a human typed**. Not the assistant's words, not tool
calls, not tool results, not thinking, and not messages the harness injected
(subagent-completion notices, context-truncation notices, continuation prompts,
the `/skill load` follow-up prompt).

## What the user sees

**A question in a chat channel** — the agent picks the options and answers:

> **Operator:** find the session where I asked about the flaky auth test
>
> **Agent:** Two sessions match.
>
> `20261014-093022-118` | anthropic/claude-opus-4 | fix flaky auth test | last active: 2026-10-14 10:22
>   hits: 3
>   #42 [user] the flaky auth test in api_test.go keeps failing on CI only
>   #87 [user] ok but why does the auth test pass locally
>   #103 [user] so is the auth test itself flaky or is CI
> `20261020-161500-004` | anthropic/claude-sonnet-4 | auth refactor | last active: 2026-10-20 17:03
>   hits: 1
>   #12 [user] does this affect the flaky auth test

**A narrow request** — the person asks for something specific; the agent sets
`from: user` and a repo filter without being asked:

> **Operator:** did I ever actually ask for that, or was it my idea after?
>
> **Agent:** You asked for it, in your own words — twice:
> ...

**A search where the match is in harness text, not human text** — with
`from: user` it does not appear:

> **Operator:** find where I asked about context truncation
>
> **Agent:** No sessions match. (There are sessions whose *harness notices*
> mention it, but you never asked about it in your own words.)

**Searching from inside a session never returns that session.** The current
session and its ancestors are excluded from results — a session reading its own
transcript is a feedback loop the harness refuses:

> **Operator:** search this conversation for "oauth"
>
> **Agent:** I can't search this conversation from inside it — that's excluded
> by design. Searching everything else… (results follow)

**No results** says so plainly, and says what was searched:

> **Agent:** No sessions match "kubernetes ingress" in your own messages.

**Too many results** — the reply says the total and narrows rather than dumping:

> **Agent:** 84 sessions match. Here are the 20 most recent; narrow it by repo
> or date? (all 84 counted)

## Constraints

- **Search never returns secrets.** A snippet is redacted exactly as a
  transcript read is; a secret-bearing tool result never reaches the chat.
- **Search never returns the searching session, or any of its ancestors.**
  (Existing behaviour, kept.)
- **Search never returns the assistant's words under `from: user`.** Getting
  this wrong is the requirement failing, not a rough edge.
- **Every reply is bounded.** A broad query never floods a chat channel or the
  agent's context: result rows are capped and each snippet is short.
- **A result row is always actionable.** If the agent sees a hit, it can fetch
  that hit's context without re-searching: the row carries a message index that
  `action=get around_index` accepts.
- **Under `from: user`, a session description does not count as a match.** A
  description is metadata a person set, not a message they sent. Descriptions
  still match under `from: any`.
- **No new `/`-command.** The chat grammar is unchanged.
- **Snippets are readable text, not stored-format noise.** Never raw JSONL, never
  escaped JSON, never a bare match with no surrounding words.

## Out of scope

Explicitly not this feature — findings here are not defects in it:

- Semantic/embedding search. The opcode keeps its existing backend selection;
  this work defines *what* is matched and *what* comes back, not a new index.
- Cross-conversation routing of a chat reply into another tab.
- Rate limiting on chat commands (pre-existing gap, affects every command).
- Redacting tool-call **arguments** on disk or over the websocket (pre-existing).
- The web frontend's own session list/search UI.
- Re-indexing historical transcripts beyond what the existing conversation index
  already provides.

## Done when

1. From Telegram and Signal, a plain-language request produces the right
   sessions, and the reply is a readable, bounded list.
2. `from: user` matches only human-typed text: a session whose only occurrence
   is assistant text, a tool result, or a harness-injected notice does **not**
   match; a session where the human said it does.
3. Every result row carries a message index, and `action=get around_index=<that>`
   shows the matching message.
4. A session matching in several places reports the true total hit count, and
   shows more than the first match.
5. `repo`, `channel`, `agent`, `since`/`before`, `archived`, `sessions`, and
   `include_children` each narrow the result set correctly.
6. A snippet that would have contained a secret-opcode tool result is redacted.
7. Searching from inside a session still never returns that session or its
   ancestors.
8. The chat grammar is unchanged — no new `/`-command exists, and `/help` is
   not extended with one.
9. Under `from: user`, a session whose only match is its *description* does not
   appear; under `from: any` it does.
10. `include_children` defaults to false: a sub-agent transcript containing the
    query does not appear unless the agent asks for it.

---

## Decisions taken

Operator accepted all five defaults on 2026-12-01. They are requirements now,
not preferences; changing one is a scope change request.

1. **`from: user` = human-typed text.** Role `User` minus the known harness
   injections (tool results, truncation notice, continuation prompt,
   subagent-completion notices, the `/skill load` follow-up prompt). CLI and web
   turns count, not just chat-channel messages carrying `msgOrigin`.
2. **Descriptions do not match under `from: user`.** They still match under
   `from: any`.
3. **At most 3 snippets per session**, plus the true total hit count.
4. **Sub-agent transcripts are excluded by default**, included only when the
   caller sets `include_children`.
5. **A row's message index is the global `conversation.jsonl` line index** —
   the same coordinate `get around_index` already accepts.

---

## Notes for the design phase

Facts recorded so the design does not have to rediscover them. **Not
requirements.**

- `SessionSearchBackend.ssbSearch :: SealPaths -> Text -> Bool -> IO [SessionSearchResult]`
  takes only a query and an archived flag, and `SessionSearchResult = (SessionMeta, Text)`
  — there is no room for filters or for an index. Widening this handle is the
  core of the work.
- `SessionMeta` already carries what most filters need, unfiltered today:
  `smChannel`, `smAgent`, `smRepoUrl`, `smMachine`, `smCreatedAt`,
  `smLastActive`, `smDescription`.
- `Message.msgRole` is **not** a reliable "human typed this" signal. Role `User`
  also carries tool results (`Message User results` in `Seal/Agent/Loop.hs`),
  the truncation notice and continuation prompt
  (`Seal/Agent/ContextTruncation.hs`, `Seal/Agent/Loop.hs`), and
  subagent-completion messages (`Seal/Handles/Transcript.hs`,
  `completionMessage` in `Seal/ISA/Ops/Agent.hs`).
- `Message.msgOrigin` is set only when the message arrived with a
  `MessageSource`, so it distinguishes chat-channel messages but is absent for
  some web/CLI turns. It is a strong signal, not a complete one.
- `conversation.idx` gives line offsets, so a line index from search and
  `get around_index` are the same coordinate space.
- `handleSearch` today returns only the **first** matching block per session
  (`fullTranscriptSnippet` → `searchBatch` → `firstMatchSnippet`), and does
  **not** call `redactWindowedRead` — while `handleGet` does. That asymmetry is
  the gap Constraint 1 closes.
- The ripgrep backend matches the whole JSONL line, so it matches role tags,
  tool names, and tool results — a different match set from the in-memory
  backend. Filtering by author has to apply to both, or the backends diverge.
- Search currently always includes child (sub-agent) results via
  `listChildSessions`; `include_children` makes that explicit rather than
  changing it silently.
- `Seal/ISA/RepeatDetect.hs` scopes repeat detection to `SESSION_MANAGE`, so
  four identical searches in one session are blocked. Iterative narrowing is
  expected to be distinct queries; the design should confirm that holds.
