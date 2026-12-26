# Enforcing `allow_from` on the inbound path — learnings

Branch `security/enforce-channel-allow-from-332`. Task: make `allow_from` a
real admission control on Signal and Telegram, instead of a field that was
parsed and then ignored.

## The bug was a write-only field, and the code said otherwise

`allow_from` was parsed, validated via `mkUserId`, and threaded correctly
through `resolveChannelConfig` and `forkResolvedChannel` into
`sccAllowList`/`tccAllowList` — where it stopped. Both fields appeared
repo-wide only at their declaration and their assignment. `isAllowed` existed
with property tests and had **no production call site**.

The reason this survived review is more useful than the bug: the Haddocks
claimed the guarantee. `Telegram.hs` said the reader "allow-lists the sender";
`Signal.hs` said the same; the module headers said the wrapper included "the
allow-list". A reviewer checking the claim against the code finds the field
and the assignment and moves on. **A comment asserting a boundary is not
evidence of one.** When a security property is claimed in prose, grep for the
predicate's call sites, not for the field.

This is the second time in this repo: the Telegram notification-policy
learnings record the same failure ("the review prompt *asserted* an allow-list
gate existed and it did not"). That is now a pattern, not an incident.

## Severity was higher than the filed issue said

Issue #332 framed it as confidentiality — a stranger redirects agent output
into their own chat. Correct, but not the worst part. Because
`convKeyFromSource` keys on the server-derived conversation id, an unknown
sender is an unknown *key*, so `resolveSession` mints them a session and runs a
full agent turn with the full opcode registry. That is capability, not
disclosure: Signal and Telegram bypass the passkey + origin gate that protects
the same tool surface on the web.

Lesson: when triaging a filed security issue, re-derive the impact from the
code rather than adopting the reporter's framing. The framing here would have
produced a narrower fix (stop the redirect) that still left strangers with
agent sessions.

## The ordering was the fix, not the check

The reader loop wrote the reply target unconditionally:

```haskell
writeIORef (tccLastChat ch) (Just replyTo)
atomically (writeTQueue (tccInbox ch) (...))
```

Every send and edit reads that ref, so checking admission *after* the write
would have left the retarget intact while making the field look enforced. The
test that pins this is "does not let a non-allow-listed sender retarget
replies": seed the target as Alice, deliver a stranger's message, then assert a
real send still goes to Alice. A test asserting only "the inbox is empty" would
pass with the check in the wrong place.

## Two live channels, and I checked for a third

`Seal.Channels.Loop` still exists and is still imported by `serve`, which looks
like a third receive path. It is not — it now holds only `ChannelDeps`; the
legacy receive loop was deleted in an earlier refactor. Worth the two minutes:
"all chat channels" is a scope claim, and fixing two of three would have been
exactly the bug being fixed.

## Process notes

- **Tests first, and mutation-checked.** Four rejection tests failed for the
  right reasons before the change. Afterwards I neutered the check
  (`admission AllowAll` instead of `admission (sccAllowList ch)`) and confirmed
  exactly the three Signal rejection tests fail. A `-Werror` codebase makes
  crude mutation (deleting lines) a compile error, so mutating the *argument*
  rather than removing code is the workable form.
- **`make check` cannot run here.** `flake.nix`'s `npmDepsHash` no longer
  matches `frontend/package-lock.json`, so `nix develop` fails to evaluate
  before reaching any Haskell. The frontend's own vite build succeeds.
  `cabal`, `ghc-9.12.4` and `hlint` are on PATH from the store, so
  `cabal build`/`cabal test`/`hlint` run directly and cover the same gate. This
  needs fixing separately or CI will diverge from local.
- **Two pre-existing test failures** in `Seal.Command.New` ("WU-10 /new -x
  machine override") fail on a clean tree — verified by stashing. Not caused by
  this work; they need their own issue.
- **`make lint` covers `src/ test/` only**, so 7 pre-existing hints in
  `src-chat-channels/` never fail CI. My new code is clean repo-wide, but the
  lint scope gap is worth knowing before trusting "no hints".

## What is still not guaranteed

Enforcing `allow_from` closes the hole that was reported. It does not make
these channels a strong boundary:

- **Authorization, not authentication.** Anyone holding the bot token or the
  phone number can still reach the channel; `allow_from` decides which of them
  is *processed*. That is the right control for the threat, but it is not a
  substitute for the passkey gate on the web.
- **The reply target is still last-writer-wins.** Now only admitted senders can
  write it, which is sufficient, but deriving it from the authorized
  conversation would be structurally safer. Deferred in the frozen
  requirements, not forgotten.
- **No inbound rate limiting.** A message flood is still unbounded work.
- **Group chats.** `allow_from` matches one identity; an allow-listed member of
  a group where others can also speak is not expressible today.
