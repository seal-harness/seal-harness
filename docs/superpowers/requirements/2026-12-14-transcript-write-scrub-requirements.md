# Final-step secret scrub — Requirements

**Status**: awaiting human approval.
**Branch**: `security/transcript-write-scrub`
**Scope**: A vault value that the agent has read cannot be persisted to a
transcript by the model repeating it.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

---

## Why this exists

PR #452 fixed the structural leak: a `SECRET_MANAGE` call's argument and result
are redacted, so the *block* no longer carries the value. A live run against a
real model then showed the remaining gap plainly. Asked to read a secret, the
model did — and then wrote it into its own reply:

```
GH_TOKEN: `LIVE-CANARY-ghp-9f3a2b7c1d`
```

That text is a `CbText` block. Nothing redacts it, and it is on disk.

`Seal.Security.Scrub` already does the hard part: given the vault's known
values, `scrubDetail` removes them wherever they sit, plus `Bearer` tokens,
`api_key=…`, prefixed tokens and URL credentials. It is used today for
turn-failure text. This feature calls it at the last step before anything is
written.

## Behaviour

Every byte bound for a transcript passes through one check before it is
written. If it contains a value the vault knows, the value is replaced with the
existing `[redacted]` marker.

| where | what happens |
|---|---|
| the model quotes a vault value in its reply | `[redacted]` |
| the model quotes it inside code, quotes, or a JSON blob | `[redacted]` |
| the value appears in a tool result from a *non*-secret opcode | `[redacted]` |
| a `SECRET_MANAGE` argument or result | unchanged from #452 — already redacted |
| ordinary text containing no vault value | **unchanged, byte for byte** |

## What the user sees

A session where the model read and repeated a secret:

```
SECRET_MANAGE  {"action":"get","name":"GH_TOKEN"}
               <redacted:secret>
Assistant      Here it is: [redacted]
```

The audit trail is unaffected: the `SECRET_MANAGE` row still says which action
ran and which key it touched.

## Constraints

- **The model is never blinded mid-turn.** The scrub applies to what is
  *written*, not to what the model is given during the turn in progress. A
  `get` still returns its value to the in-memory loop, so a tool that must use
  a secret (passing it to another opcode, for instance) keeps working. Only the
  durable copy is scrubbed.
- **Ordinary text is untouched.** A transcript that contains no vault value is
  written exactly as before, byte for byte. The scrub may not reformat, reorder
  or re-encode anything it does not redact.
- **It fails closed on the read side.** If the vault cannot be opened, or is
  locked, the scrub still runs its pattern rules; it must never silently skip
  because the value list was unavailable. What it cannot do is stated in the
  log, not hidden.
- **It cannot be slower than the write path can afford.** Reading every vault
  value per append is not acceptable; the values are cached, and the cache is
  invalidated when a secret is written or deleted.
- **It does not touch `~/.seal/`.** No new file, no new store; `security.toml`,
  `keys/`, `config/vault/` remain operator-only.

## Out of scope

1. **Transformed secrets.** Base64, a stripped prefix (`ghp_` removed and
   re-spaced), a value read out one character at a time. Anything that is not
   the vault's bytes verbatim will survive value matching. This is the honest
   boundary of the whole approach and it belongs in the changelog, not in a
   promise.
2. **Secrets that are not in the vault.** A token pasted into the chat, or one
   a command printed from a file. The pattern rules (`ghp_`, `sk-`, `Bearer`)
   catch the common shapes; nothing catches an arbitrary opaque string.
3. **Short secrets.** Values under the existing minimum length are skipped by
   design (`minSecretLength = 4`), because redacting every 1–3 character
   string would shred ordinary prose.
4. **Transcripts already written.** Same as #452: this stops new writes.
5. **The model's context window.** Scrub-on-write means the model may still
   see a value it read earlier in the *same* turn; it simply cannot persist it.

## Done when

1. A model that reads a secret and repeats it produces a transcript with no
   occurrence of that value, checked by grepping the session directory.
2. The same holds for a value echoed into a tool result from a non-secret
   opcode.
3. A transcript containing no vault value is byte-identical to today's.
4. A `get` still delivers its value to the in-memory loop within the turn (a
   tool that consumes the value still works).
5. With the vault locked or unavailable, the pattern rules still apply and the
   reason is logged.
6. Writing a new secret, or deleting one, invalidates the cache — a value
   stored this turn is scrubbed from later writes.
7. `make check` green, and a live run against a real model shows a clean
   session directory.

## Notes for the design phase

Facts the design should not rediscover. **Not requirements.**

- `Seal.Security.Scrub.scrubDetail :: Maybe [Text] -> Text -> Scrubbed` already
  exists and does value removal + pattern removal. `TurnEngine.captureDetail`
  shows how to obtain the values: `readIORef (vrHandleRef rt)` → `vhStatus` →
  `vhList` → `traverse (vhGet h)`.
- The writer is `withIndexedTranscript` in `Seal/Handles/Transcript.hs`. It has
  no vault handle: `IndexedTranscriptHandle` is pure file IO today. `TurnEngine`
  holds `tdVault`; the writer does not. That seam is the main design question.
- The scrub must not touch the in-memory message list: `Loop.hs:741` threads
  `msgs <> [assistantMsg, resultMsg]` through the turn, and `Loop.hs:238`
  re-reads from disk per turn. So scrubbing the disk copy is safe for the
  current turn and intentionally lossy for the next one.
- `captureDetail` reads *every* vault value per call. That is fine for rare
  failure text and not fine per append; needs a cache keyed on vault state.
- The marker differs: `Scrub` uses `[redacted]`, the transcript uses
  `<redacted:secret>`. Pick one deliberately and say why, or keep both with a
  stated rationale (pattern-matched text vs. a known-secret block).
