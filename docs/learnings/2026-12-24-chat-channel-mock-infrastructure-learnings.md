# Learnings — chat-channel mocking infrastructure

<!-- Feature: the chat-channel mocking infrastructure (6 WUs, branch docs/chat-channel-mock-requirements) -->

## What took the longest: the gates found prose, not mechanisms

The design review gate ran **10 rounds** and the plan review gate **9 rounds**,
five and three reviewers per round. Since round 2 of the design and round 2 of
the plan, *every* finding was a citation, a count, a step reference or a grep
pattern — never a wrong mechanism. Two observations worth carrying forward:

- **A gate round that finds only anchors is a signal to stop.** The design
  gate's own proportionality rule says three consecutive non-substantive
  rounds means the design is done. We went 8 rounds past that. The operator
  stopped it, twice, by decision.
- **The fix for a bad citation is a *measurement*, not a re-read.** The two
  worst plan findings were a grep that could never fail
  (`telegramApiBase <\s*\+' — rg reads `\s` as a literal `s`) and a grep that
  could never pass (`api.telegram.org` survives in `Telegram.hs` by design).
  Running the pattern against the current tree settles both in one call.

## What was actually load-bearing in the code

- **`tgAwaitTurn` must BLOCK (STM `readTQueue` under `timeout`), not poll.**
  A `tryReadTQueue` returns `Nothing` in microseconds when the queue is empty,
  so a forked turn would be seen as "no turn" and the timeout would be dead
  code. The adversarial reviewer caught it; the fix is the difference between
  `Nothing` meaning *slow* and meaning *absent*.
- **A `machines.toml` absence assert must run AFTER the deps are built**, or
  it can only ever pass on a fresh temp dir — it has to be where a facade
  write would land, not before it.
- **The `-Werror` record-literal rule.** `BootPlan` (5 fields) and `StreamGuard`
  (6) must be named field-by-field; a partial literal does not compile. Every
  plan round that wrote one got caught — twice.
- **A `newtype`'s constructor must not be exported** when a hand-built value
  could smuggle a path into a token-bearing URL (`TelegramOrigin`).
- **Keep the old `Text`-taking helper as a wrapper** (`tgFetchAttachment`,
  `mkRealSignalChatTransport`) — that is what makes "no existing spec is
  edited" true, without weakening the new typed seam.

## The harness / out-of-tree proof

- **An out-of-tree package needs the repo's own `cabal.project` pins**
  (7 `source-repository-package` stanzas + `allow-newer:`) — `seal-harness` is
  not on Hackage and will not configure without them. Copy `cabal.project`
  and prepend `packages: . <checkout>`.
- **The throwaway executable must be `-threaded`** — without it the Warp
  server and the HTTP client cannot run concurrently
  (`TimerManager requires linking against the threaded runtime`).
- **A stand-in `signal-cli` is ~15 lines of /bin/sh**: answer `--version`,
  emit one `receive` frame in a subshell (a pipe is block-buffered, so a bare
  printf would not flush), then loop reading stdin and answer every `send`
  with a `{"jsonrpc":"2.0","result":{"timestamp":…},"id":…}` line.
- **The Telegram Bot API path is `/bot<token>/<method>` — one segment**,
  not two (`pathInfo` gives `["bot123:TEST","sendMessage"]`), so a
  pattern-match stand-in must match the first element as a whole.

## Small hazards found along the way

- **`grep -n … <dir>` exits 2 on a directory** and would "pass" a DoD that
  says "returns nothing" — always use `rg` for a directory grep in a DoD.
- **`System.Directory`'s `doesFileExist` on a directory** is `False`; to
  snapshot `~/.seal` use `listDirectory` + `getModificationTime` per entry.
  `stat -c` (GNU) vs `-f` (BSD) differ — this host is GNU `stat -c`.
- **One pre-existing test is environment-dependent**:
  `Seal.Command.Model / list shows a configured section default` fails when a
  live local ollama answers `/api/tags`; and
  `OllamaReadiness / classifyProbeFailure` (a real refused connect) can flake.
  Neither is caused by the channel work — verify a suite failure against a
  `git stash` baseline before treating it as yours.
- **A 9-round plan gate left the plan's gate-log section tangled** (duplicate
  rows from repeated patch edits) — rewriting it as one chronological record
  was cheaper than unpicking it.
