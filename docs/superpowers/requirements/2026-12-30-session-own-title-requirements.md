# A session names itself — Requirements

**Status**: approved 2026-12-30 — operator accepted all five flagged defaults
(replied "defaults"); each is recorded under "Decisions taken" below.
**Branch**: `session/own-title-requirements`
**Scope**: a session can set its own display title through `SESSION_MANAGE action="retitle"`, as long as the person has not named it.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.
> Everything about *how* it works belongs in the design.

---

## Behaviour

A session may name **itself** — no person and, in particular, no other session.

```
SESSION_MANAGE
  action=retitle
  title   the name to show                                 (required)
```

There is **no** session id argument. The action names the calling session and
nothing else: a session cannot retitle another session, a parent, or a
sub-agent's transcript.

The **guard**. If the person has given the session a title (the pencil in the
transcript header), the session may not change it. The guard is enforced by
the harness when the write happens — not by asking the model nicely in the tool
description. A model that calls it anyway is refused, not silently obeyed.

When the person has **not** named the session, the session's title replaces
whatever the session was being called: the opening of its first message. That
is the whole point — "what did I talk about in that session?" instead of the
first sentence the person typed.

The session may retitle itself **more than once** while the person has not
named it: a session that started as "fix the build" and became "flaky auth
test in CI" may say so.

A name the session set is a **session name like any other**. It appears
everywhere a person sees the session's name — the left rail, the transcript
header — and it updates live, with no refresh. If the person then names the
session themselves, the person wins; the session's name is replaced, and the
session cannot set it again.

**Clearing the person's title hands naming back.** A person who empties the
title field has said "you name it". If the session had a title of its own
before the person took over, that title shows again; the session may set a
new one from there on.

## What the user sees

**A session names itself after the first turn.** The person types a long,
rambling opening request; the rail does not keep the first ten words of it:

> **Rail:**
> ```
> ● Flaky auth test in CI              2 min
> ● Upgrade the gateway dependencies   yesterday
> ```

**A person renames it, and the session stops.** The person clicks the pencil and
types a name. The session tries to name it again later — and is told no:

> **Agent:** I tried to update the session title, but you've already named this
> session "Auth refactor", so I've left it alone.

**The person clears their title** — the session may name itself again, and the
name the session had before the person's edit is what shows until it does:

> **Header (empty title field):** placeholder `Flaky auth test in CI`

**A rename shows live.** No reload; every open tab and the rail change at once.

**A refusal is not an error.** The session is told plainly that the person has
named it, and it stops. Nothing in the transcript looks broken.

## Constraints

- **A person's title is never overwritten by a session — not once.** This is the
  requirement; anything that can violate it (a race, a stale read, a second
  call) is a defect in the feature, not a rough edge.
- **No other session can be renamed.** Not a parent, not a child, not a session
  discovered by search. The action takes no target.
- **A sub-agent does not rename itself.** Naming belongs to the session the
  person is looking at; a sub-agent's transcript is not a row in the rail.
- **A title is one short line.** Newlines and runs of whitespace collapse to a
  single space, and the title is cut at a length that fits the rail (80
  characters). A model that returns a paragraph gets a truncated rail label,
  not a broken layout.
- **A session cannot clear the title.** An empty or whitespace-only title is
  refused; only a person can take a title away.
- **The title is not secret-bearing by construction, so it is not redacted.**
  A title is model-written text displayed to a person — the design must keep
  the session from being *encouraged* to put sensitive material in it, and the
  tool description must say so.
- **Every session, every channel.** A session on any provider, any channel
  (web, CLI, Telegram, Signal), may name itself; `SESSION_MANAGE` is already
  exposed anywhere the session runs.

## Out of scope

Explicitly not this feature — findings here are not defects in it:

- **Generating the title for the model.** No summarizer, no harness-side naming
  call: the session's own model chooses the name and calls the opcode.
- **Suggesting a title to a person for one-click approval.** The session either
  names itself or it does not.
- **An undo history for titles**, a "named by the agent" badge in the UI, or
  showing both the person's and the session's name at once.
- **Limiting how often a session may retitle itself.** (Repeat-detection of
  identical `SESSION_MANAGE` calls already applies generally.)
- **Naming sub-agent transcripts** individually.
- **Renaming a session from a chat channel with a `/`-command.** No new
  grammar; a person renames through the web pencil as today.
- **Titles for harness tabs** (tmux/ssh) — they are not sessions.
- **Forking**: a fork does not inherit either title (already true today for a
  person's title).

## Done when

1. A session that calls `SESSION_MANAGE action="retitle"` with a title, on a
   session no person has named, shows that title in the rail and the header,
   live, without a reload.
2. Once a person has named the session, the same call changes nothing: the
   person's title remains, in the rail, in the header, and in `session.json`.
3. The refusal tells the session the person has named it, and the transcript
   does not render the refusal as an error.
4. A session that has not been named by a person can retitle itself a second
   time, and the newer title wins.
5. A person clearing their title reveals the session's own title (if it set
   one) and re-allows the session to set a new one.
6. A whitespace-only or missing `title` is refused; an over-long title is cut
   to 80 characters; a multi-line title renders on one line.
7. `action="retitle"` accepts no session id: no call can rename a session
   other than the caller, and a sub-agent's registry does not offer the action.
8. A session on a chat channel (Telegram/Signal) can name itself, and the name
   appears in the notification header the channel shows.
9. A session that never calls `retitle` behaves exactly as today: the rail
   still names it by its first message.

## Decisions taken

Operator accepted all five defaults on 2026-12-30. They are requirements now,
not preferences; changing one is a scope change request.

1. **The guard keys on the person having a title *now*.** Clearing the field is
   the person saying "you name it": the session may name itself again.
2. **The refusal is a quiet no** — the call succeeds, reporting
   "not applied: the person named this session", and the session stops.
   Nothing renders in the transcript as an error.
3. **The title is one line**, whitespace collapsed, cut to 80 characters.
4. **After a person renames and then clears**, the session's own title shows if
   it set one; otherwise the first-message snippet, as today.
5. **A sub-agent cannot name itself** — the action is not offered to
   sub-agents at all (the narrowed child registry drops it).

Frozen as of this approval. Any change to the above is a scope change request.

---

## Notes for the design phase

Facts recorded so the design does not have to rediscover them. **Not
requirements.**

- `SESSION_MANAGE` is `sessionManageOp` in `Seal.ISA.Ops.Session`; actions are
  parsed by `parseSessionAction`, authorized by `authorizeManage` (which
  returns `Right ()` for `new`/`list`), and dispatched in `toRun`. The action
  enum appears twice: the schema `enum` and the description string
  `manageDescription` (golden-tested), and again in `sessionSearchOnlyOp`'s
  narrowed enum and `T.replace`d description — the child registry is what
  decides whether a sub-agent sees the action.
- `Seal.Session.Store.updateSessionDescription` is the existing write path for
  the person's title (`PUT /api/sessions/:id/description` →
  `handleSessionDescription` → `triggerBroadcast`). It normalizes whitespace-only
  to `Nothing` and touches only `smDescription`.
- The display cascade is `description || autoSummary || firstMessageSnippet ||
  agent || 'New session'` (frontend `sessionTitle` in
  `frontend/src/core/wire/session.ts`; mirrored in
  `seal-harness/src-chat-channels/Seal/Channels/Chat/Loop.hs` and
  `frontend/src/core/transcript/origin.ts`). `autoSummary` is already in the
  wire shape and always `null` (`SessionJson.hs`). Whichever field the
  session's title lands in, all four places must agree, including the
  chat-channel notification header.
- `SessionMeta.smDescription` is the person's field. A separate field (or
  reusing `autoSummary`) is a design choice; the guard needs to distinguish
  "person named it" from "session named it".
- There is no gateway broadcast path from inside an opcode: `triggerBroadcast`
  lives in `Seal.Gateway.API`/`Send`. The web sidebar updates on the
  lists broadcast; a session's retitle needs the same effect (or the lists
  reload on the next turn boundary).
- `Seal.Gateway.Send.plainTurnAccepted` already special-cases the "untitled"
  case by broadcasting once the first message hits disk — the same trigger
  point may serve a retitle broadcast.
- `manageDescription` is golden-tested; adding an action changes both the
  description and the schema enum, and the `sessionSearchOnlyOp` narrowing
  must not accidentally widen the child registry.
- `Seal.ISA.RepeatDetect` scopes repeat detection to `SESSION_MANAGE`, so
  repeated identical `retitle` calls would be blocked by the existing rule.
- `SessionMeta` on a fork (`forkSession`) sets only `smBranchedFrom`; the child
  keeps its own fresh meta, so no title inheritance exists to preserve.
