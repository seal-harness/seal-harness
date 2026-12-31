# Context-window warning — Design (Rev 2)

**Requirements**: `docs/superpowers/requirements/2026-12-06-context-window-warning-requirements.md`
(approved 2026-12-06; the five accepted defaults are recorded in that document's
approval record).
**Branch**: `web/context-window-warning`
**Rev 2**: acts on the five-agent design gate. Triage at §0.

> Every claim below was read from the tree at the branch point (`53bbd9c`).
> File:line references are to that commit.

## 0. Gate triage

Five reviewers: PM, Architect, Designer, Security, CTO. Architect APPROVED with
all six of its claims verified. The rest returned NEEDS_REVISION.

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | Percent floored (`div`) while the status bar rounds → `161000/200000` shows **80%** in the notice and **81%** in the bar; at threshold 81 the bar says 81% and no warning fires | CTO, Designer | IN SCOPE | §6: `(used*100 + window`div`2) div window`; midpoint test |
| 2 | Warning placed after the wake-up hook, so the notice anchors to the *synthetic* turn's entry | Designer | IN SCOPE | §4: before `tdOnTurnEnd` |
| 3 | GET returns "the file's value"; Done-when 7 says "the value in effect" — they differ when the file holds an out-of-range number | PM | IN SCOPE | §8: return the *resolved* value |
| 4 | QuickCheck asserts percent `∈ 0..100`, but `div` is unclamped and `used > window` is reachable | CTO, Security, Designer | IN SCOPE | §6: clamp to 100 and say so in the text; bound the generators |
| 5 | Three page strings from the requirements have no owner, incl. the only explanation of "once per session" | PM, Designer | IN SCOPE | §9 + WU-5 DoD |
| 6 | `test/Seal/Core/TurnEngineSpec.hs` does not exist; the bracket tests live in `SendSpec.hs` | CTO, Designer | IN SCOPE | WU-3 names `SendSpec.hs` |
| 7 | "A broker that throws" cannot fail — `fanOut` catches everything | CTO | IN SCOPE | WU-3: a reachable failure instead |
| 8 | WU-4 emits a frame no client can decode until WU-5 | CTO | IN SCOPE | Move the decode case into WU-4 |
| 9 | The bracket has no ordering test (today: `"idle" \`elem\``) | CTO | IN SCOPE | WU-3: characterising test green *before* the insertion |
| 10 | The warning is e2e-untestable: `fake:latest` has no window, and the fake reports 30 tokens | CTO | IN SCOPE | WU-5: table-known model + configurable usage |
| 11 | `make check` does not run `make coverage`, which is the gated one | CTO | IN SCOPE | WU-5 DoD + §10 preamble |
| 12 | The new route's protection is inherited but unasserted (sessionless PUT) | Security | IN SCOPE | §8 + WU-4 DoD |
| 13 | The notice must not be persisted — that is the whole no-oracle property | Security | IN SCOPE | WU-3 DoD |
| 14 | Unreadable `config.toml` at turn end is undefined and user-visible | Designer | IN SCOPE | §7: log and skip, per `loadAttachmentLimits` |
| 15 | Requirement 8 says "startup warning"; the design emits per-turn | PM, CTO, Designer | **CONSTRAINT CORRECTION** | Reworded (§7) — the cited precedent is itself resolution-time |
| 16 | A local same-UID process can PUT settings under `mode = "none"` | Security | **PRE-EXISTING** | §11 one line; issue filed; not fixed here |
| 17 | `SEAL_HOME` weakens the name-based `.seal` path block | Security | **PRE-EXISTING** | §11 one line; repo-wide, not this feature |
| 18 | Fold WU-2 into `Seal.Agent.ContextTruncation` — same layer, already pure | CTO | Suggestion | Accepted |
| 19 | WU-1's test file is `Config/FileSpec.hs`, not `ConfigSpec.hs` | CTO | Suggestion | Accepted |
| 20 | Name `StreamBroker`'s fields rather than a 12th positional `<*>` | CTO | Suggestion | Accepted |
| 21 | `compactCount`'s unit-promotion loop needs cases (`999960 ⇒ 1M`, `⇒ B`) | Designer | Suggestion | Accepted |
| 22 | `routes.test.ts` enumerates sections by hand | Designer | Suggestion | Accepted |
| 23 | PUT's *response body* must be the full settings JSON | Designer | Suggestion | Accepted |
| 24 | State that the web line is ephemeral and why (reload loses it) | Designer, Security | Suggestion | §9, §11 |
| 25 | `renderContextWarning`'s narrow type is the *reason* the text is server-side | Security | Suggestion | §6 |
| 26 | One producer leaks less than per-surface rendering | Security | Suggestion | §6 |
| 27 | The legacy app swallows an unknown frame | Designer | Accepted | §9 |
| 28 | The vault-locked state is irrelevant here — say so | Designer | Accepted | §11 |
| 29 | A failed turn warns from the *previous* response's occupancy | Designer | Accepted | §11 |
| 30 | `ChangedArea` group headings vanish in slim mode | Designer | Accepted | §9 |
| 31 | Requirement 2's real content needs its own assertion (web turn warns a *subscribed channel*) | CTO | Accepted | WU-3 DoD |
| 32 | A bad hand-typed value is invisible in the UI (shows the resolved default) | Designer | Accepted | §11 |

**Zero NEW REQUIREMENTS.** No reviewer tried to add scope.

## 1. The shape of the feature

One pure decision, three delivery surfaces, one setting.

```
turn ends (bracket release, TurnEngine)
   │  load [context] → threshold            (WU-1)
   │  model window; 0 = unknown → stop
   │  occupancy ← sefTokensUsed, already on the wire
   ▼
contextWarning threshold occupancy window    -- pure (WU-2)
   │  Nothing → nothing happens
   │  Just w  → claim "warned" for this session   -- one STM transaction (WU-3)
   ▼
   ├─ web      BeEntryRecorded, NO `direction` key  → a transcript line, not stored
   └─ channels replyFanout                            → Signal and Telegram
```

**The benefit has an asymmetry worth stating first.** The web status bar already
shows `168.2k / 200k (84%)` (`StatusBar.tsx:27`), so on web this feature mostly
*relocates* a figure already on screen into the place the person is reading. On
**Signal and Telegram there is no status bar at all** — `tokensUsed` reaches only
the web frontend (`SessionJson.hs:122` → `BottomBar`/`StatusBar`). A chat-only
operator has, today, no signal whatsoever that the conversation has outgrown its
window. That is the feature: *a person talking to Seal from Telegram or Signal
learns, before replies start degrading, that the context is nearly full.*

Nothing is new machinery. The numerator, the denominator, the web notice frame,
the channel fan-out, the settings-page shape and the config-file shape all already
exist for another feature; this wires them together behind one threshold.

## 2. Why each existing piece is the right one

| Need | Existing thing | Where |
|---|---|---|
| Context occupancy | `sefTokensUsed` — `input + output` of the most recent completed response | `Seal.Gateway.Transcript:1105` |
| The window | `modelContextWindow` — `0` for an unknown model, exactly the "never warn" case | `Seal.Providers.ContextWindow:17` |
| A web line that is not stored | `BeEntryRecorded` whose entry has `id`/`role`/`content` and **no `direction` key** → frontend `notice` frame → a line Seal said | `Seal.Gateway.Send:373`, `frontend/src/core/wire/stream.ts:200-205` |
| A line to every subscribed chat channel | `replyFanout` → `chSend` per `ChannelHandle`; dedupe is **by label**, so a Telegram and a Signal handle coexist for one session | `Seal.Session.Lock:205`, `:168-181` |
| A per-session in-memory mark | `sbNeedsYou` / `sbFailed` / `sbLeftAsking` | `Seal.Gateway.StreamBroker:104` |
| A config section with bounds + fallback warning | `[attachments]` + `resolveAttachmentLimits` | `Seal.Config.File:242` |
| A settings GET/PUT with `{value, defaults, bounds}` | `/api/settings/attachments` + `AttachmentSettings` | `Seal.Gateway.API:968`, `Seal.Gateway.AttachmentSettings:61` |
| The settings page | `createAttachmentsPage` + `AttachmentsPage` | `core/settings/attachments.ts:59`, `ui/settings/AttachmentsPage.tsx:13` |

**No route-table churn.** `/api/settings/attachments` is a `dispatchApi` arm only;
`Route.hs` has no settings constructor and `expectedRouteCount = 93`
(`ApiRouteSpec.hs:17`) counts GADT routes only. Verified twice.

**No new import cycle either** (round-2 verification). `announceContextWarning`
lives in `Seal.Gateway.Broadcast`, which already imports `Seal.Agent.Def.Workdir`
and the other `Seal.Agent.*` modules it needs; `Seal.Agent.ContextTruncation`
imports only `Data.Aeson`/`Data.Text`/`Seal.Attachment`/`Seal.Providers.Class`,
so the edge `Broadcast → ContextTruncation` cannot close a loop.
`Seal.Core.TurnEngine` already imports `Seal.Session.Lock` (`:154`).

## 3. Occupancy: which number

The requirements pin the numerator to the figure the status bar shows — `tokensUsed`
(`input + output` of the last completed response). Their prose also calls it "the
size of the request the model was just sent", which is `input` alone. They differ by
the last response's output.

**This design uses `tokensUsed`**, for one reason: the warning's percentage must
never contradict the visible status bar, and `input + output` is also a better
estimate of the **next** request's size — which is what the warning is about. The
cost, stated plainly: the warning can fire up to one response-length earlier than
the literal reading. That is the right trade and the only place the requirements'
prose and their pinned numerator disagree.

`sefTokensUsed` is `Nothing` when no response recorded non-zero usage — "no
measurement, no warning".

## 4. Where the check runs — and the ordering it must respect

The warning is broadcast **in the bracket's release action**, after the reply
fan-out and **before** the wake-up hook:

```haskell
-- in the release action, currently lines 707-742 then 732-742:
… noteLastTurnOutcome … idle … fanoutLastReply/broadcastReplyDelivered …
announceContextWarning td meta          --  ◀ HERE
for_ (tdOnTurnEnd td) $ \onTurnEnd -> … --  the wake-up hook
```

Three facts force that exact slot.

1. **It must be inside the release action.** That is the only place that runs on
   both the success and the exception path (the code says so itself, "the call site
   is the release action on purpose: it runs on the exception path too"). Placing
   it after the `bracket` expression would run outside the failure path. The
   provider-resolution early return never enters the bracket, so it never warns —
   correct, no turn ran, no new usage.
2. **It must not precede the idle broadcast.** A session-scoped `broadcast` calls
   `touchThinking` (`StreamBroker.hs:411`), which refreshes a session's stamp only
   if it is *already* in the thinking set. It is safe here **only** because
   `broadcastHarnessStatus … "idle"` already removed the mark via
   `setThinking … False` (`:585-599`). Reorder the warning before the idle signal
   and the session is silently resurrected as "thinking" on the sidebar. This is a
   load-bearing constraint, not a style choice.
3. **It must precede `tdOnTurnEnd`.** That hook is `wakeOnPendingCompletions`
   (`Send.hs:347`), which starts a **synthetic turn that immediately records and
   broadcasts a request entry**. The web notice's position is not chosen by the
   frame: it is derived client-side from *the newest entry the client holds when the
   frame arrives* (`core/stream/reduce.ts:155`, `core/transcript/notices.ts:24`). A
   warning broadcast after the wake-up would anchor to the synthetic turn's entry
   and render **after the wrong turn's rows** — and background sub-agent completions
   are routine, so that is not a rare race.

Requirement 9 ("the turn's reply still arrives") is satisfied by fact 1: the reply
entry was already on the wire from the loop's `aeOnEntry`, long before the cleanup.

**Gated on `tdBroker`.** The mark lives in the broker (§5), so a turn with
`tdBroker = Nothing` cannot warn: that is every CLI/TUI turn (`Cli.hs:288,350,385`),
which the requirements put out of scope. Every in-scope turn (web, Signal, Telegram)
runs in the gateway where `tdBroker = sdBroker deps` is `Just` (`Send.hs:327`;
broker created at `Serve.hs:381`). A forward note: if CLI support is ever wanted,
the mark must move out of the web broker.

## 5. "Once per session" — the broker mark

`StreamBroker` gains one field, and `newStreamBroker`'s positional applicative chain
is rewritten to **name its fields** while adding it (a 12th bare `<*>` is one
off-by-one away from a silently wrong field):

```haskell
data StreamBroker = StreamBroker
  { sbSubs         :: TVar [Subscriber]
  , sbCap          :: Int
  …
  , sbContextWarned :: TVar (Set SessionId)
    -- ^ The sessions already warned that their context is nearly full.
    -- Once-only by requirement: a later turn never warns again.
  }
```

with:

```haskell
-- | Claim the once-per-session warning. 'True' only for the caller that
-- claimed it: the check and the insert are one STM transaction. The bracket
-- release action is NOT under 'withSessionLock' (only its body is), so two
-- cleanups for one session genuinely can overlap; this is the primitive that
-- makes them harmless.
markContextWarned :: StreamBroker -> SessionId -> IO Bool
```

In-memory, so a restart may warn once more — the approved default 4. Deliberately
not in `session.json`: the requirement is a one-line courtesy, not durable state,
and it must never be written from a notification path.

**Bounded in words, not vibes:** one warning per (session × process). A hostile
channel participant is bounded to one per session, because the claim is per-session
and re-arming it requires `/new` plus filling a whole context window again —
amplification of one third-party message per window of tokens. Not a spam vector.

## 6. The pure decision and its text

Folded into the existing **`src/Seal/Agent/ContextTruncation.hs`** — already a pure,
IO-free, `AgentEnv`-free module whose header reads "Pure context window management",
imported by `Loop.hs:42`. This avoids a new module and a new `.cabal`/`test/Main.hs`
pair on the merge hotspot.

```haskell
-- | What one turn's context use came to: the two figures, together, so a
-- caller cannot transpose them (both are Ints and -Wall cannot see a swap).
data ContextOccupancy = ContextOccupancy
  { _contextOccupancy_used   :: !Int
  , _contextOccupancy_window :: !Int
  } deriving stock (Eq, Show)

data ContextWarning = ContextWarning
  { _contextWarning_percent :: !Int   -- ^ 0..100, rounded half up, clamped
  , _contextWarning_used    :: !Int
  , _contextWarning_window  :: !Int
  } deriving stock (Eq, Show)

-- | The warning for a turn that just ended, or 'Nothing' when none is due:
-- no usage, an unknown window (0), or a threshold out of range.
contextWarning :: Int -> Maybe ContextOccupancy -> Maybe ContextWarning

-- | The sentence every surface shows, identical on all three.
renderContextWarning :: ContextWarning -> Text
```

**Arithmetic — half up, matching the status bar.** `contextText` uses
`Math.round((used/window)*100)` (`core/sessions/model.ts:37`). The Haskell is
`(2 * used * 100 + window) div (2 * window)` — exact half-up for **any** window,
odd or even, so it carries no caveat about the table's contents:

| used / window | bar (`Math.round`) | this formula | floor (Rev 1) |
|---|---|---|---|
| 161000 / 200000 | 81 | **81** | 80 ← the bug |
| 169000 / 200000 | 85 | **85** | 84 ← the bug |
| 168200 / 200000 | 84 | **84** | 84 |
| 2000 / 3000 | 67 | **67** | 66 |

(All five windows in the table are even, so the simpler `window div 2` variant
would also pass today — but it is off by one on an exact tie with an **odd**
window, and a custom provider can name any model id. The doubled form costs
nothing and has no residual case.)

Flooring would show 80% in the notice and 81% in the bar — and at threshold 81
the bar would say 81% with no warning. §3 exists to prevent exactly that.

**Clamped to 100.** `used > window` is reachable (a large output after a near-full
input, e.g. 190k in + 20k out against 200k), so the percentage is
`min 100 (…)` and the text reads "at 100%". Without the clamp, WU-2's stated
property (`percent ∈ 0..100`) could not pass on a correct implementation.

**The figures compact like the status bar's `compactCount`**
(`core/sessions/model.ts:19-29`): one decimal below 1000 of a unit, no decimal at
or above, with unit promotion (k → M → B).

**The type is the security property.** `renderContextWarning :: ContextWarning ->
Text` over three `Int`s makes a session description, a model key or a prompt
fragment **structurally impossible** to attach: you cannot pass what the type has
nowhere to put. That is *why* the sentence is produced server-side rather than per
surface — and one producer also leaks **less** than three formatters would, since a
frontend one would hold `model` and `modelContextWindow` in ambient scope
(`core/sessions/model.ts`) and only the sentence crosses to the third-party
surfaces (the `context-warning-<sid>` id and the session id stay on the web frame).

Exact text, one line, no markdown (Signal and Telegram show it raw):

```
This session is at 84% of the model's context window (168.2k of 200k). Older messages may start being dropped. Start a new session when you can.
```

"Start a new session when you can" is actionable on all three surfaces: `/new` is a
loop-level command for Signal and Telegram (`Chat/Route.hs:84-85` → `ChatNewSession`).

## 7. Config: `[context]`

`Seal.Config.File`:

```haskell
-- | The @[context]@ section: when to warn that a session's context is
-- nearly full. Changed only by a person (the settings route or the file),
-- never by an opcode.
data ContextFileConfig = ContextFileConfig
  { cfcWarnAtPercent :: Maybe Int }

defaultWarnAtPercent :: Int
defaultWarnAtPercent = 80

warnAtPercentBounds :: LimitBounds      -- ^ the existing type, reused
warnAtPercentBounds = LimitBounds { _limitBounds_min = 1, _limitBounds_max = 100 }

-- | The threshold in effect, and a warning for a configured value out of
-- range (which falls back to the default) — the same contract as
-- 'resolveAttachmentLimits'.
resolveContextThreshold :: RuntimeConfig -> (Int, [Text])
```

`RuntimeConfig` gains `rcContext :: Maybe ContextFileConfig`; `runtimeConfigCodec`
gains one line.

**The out-of-range message is emitted where the value is resolved, not at boot — and
that is the requirement's own precedent.** Requirement 8 says the behaviour should
match "how an out-of-range `[attachments]` limit already behaves". That behaviour
`is` resolution-time: `Serve.hs:223` loads the config at boot and emits no per-key
range warnings at all (the only boot warnings are TLS ones at `:295,315,324`), while
`loadAttachmentLimits` is called per request (`Send.hs:807`, `API.hs:2515`) and
`resolveAttachmentLimits` returns the warning to be logged there. So this design
matches the precedent it was told to match, exactly. Message shape:

```
[context] warn_at_percent = 0 is outside 1..100; using the default 80
```

**Unreadable `config.toml` at turn end: log and skip** (designer blocker 14). If
`loadRuntimeConfig` returns `Left`, `announceContextWarning` logs one fixed sentence
and warns nothing, rather than silently applying 80 — otherwise the warning would
fire at 80 while the settings page 503s saying it cannot read the file. This mirrors
`loadAttachmentLimits` (`Attachments.hs:88`).

## 8. Settings route

New module `Seal.Gateway.ContextSettings`, a near-copy of `AttachmentSettings` with
one setting:

```haskell
contextSettingsJson  :: RuntimeConfig -> Value
applyContextSettings :: Value -> RuntimeConfig -> Either Text RuntimeConfig
```

**The GET returns the value *in effect*, not the file's raw value** — designer/PM
blocker 3. `AttachmentSettings.hs:73` already does this
(`limits = fst (resolveAttachmentLimits cfg)`, documented as "an out-of-range value
in the file shows as its default"). With a file holding `0`, the page must show `80`,
because that is what will actually happen. A page showing `0` while warnings fire at
80 is the same class of contradiction §3 exists to prevent.

Same contract as its sibling: an unknown key refuses the whole change, `null` clears
the key, an out-of-range or non-integral value is refused with a sentence naming the
range, an empty section becomes `Nothing`, and the PUT **re-applies inside the
write** (`updateRuntimeConfig (\c -> fromRight c (apply… v c))`) so a concurrent
edit to another section is kept. The PUT returns the full settings JSON — the page's
`save()` does `state.put(r.value)`.

**Protection is inherited, and it is asserted** (security blocker 12). Two layers
apply to every `/api/*` arm and neither is this feature's to reinvent:

- `accessControlMiddleware` wraps the whole `("api":_)` branch (`Server.hs:gatedApi`);
  production always passes `Just access`.
- `sameOriginVerdict` runs in `apiApp` **before** `dispatchApi` — "so no handler
  (present or future) can forget the check" (`API.hs:300-308`).

Two `dispatchApi` arms beside the attachment ones, on a new `ChangedContext` area:

```haskell
    (m', ["api", "settings", "context"]) | m' == methodGet ->
      respond =<< handleContextSettingsGet deps
    (m', ["api", "settings", "context"]) | m' == methodPut -> do
      body <- collectBody req
      respond =<< announceSaved deps ChangedContext =<< handleContextSettingsPut deps body
```

Both handlers go through `withReadableConfig`, so an unparseable file answers
**503 `settings_unreadable`** and nothing is shown or changed — the existing contract
of ten other handlers (`API.hs:871,4509,4653,…`).

`ChangedArea` gains `ChangedContext` → `changedFrameType = "context-changed"`
(`src-gateway-types/.../Stream.hs:59-70`).

## 9. Frontend

- `core/api/context.ts` — `ContextSettings = { warnAtPercent, defaults: {warnAtPercent}, bounds: {warnAtPercent: {min,max}} }`,
  `getContextSettings`, `putContextSettings`.
- `core/settings/context.ts` — `createContextPage(ports)` copying
  `createAttachmentsPage` with one field. **No shared limits-source:** Attachments
  needs `createAttachmentLimits` (`core/attachments/limits.ts`) only because every
  composer consults it; the threshold has exactly one consumer, the page. Copying
  it would add a lazy-loading state machine with no second caller.
- `ui/settings/ContextPage.tsx` — copying `AttachmentsPage.tsx:13-84`.
- `core/routes.ts` (`SettingsSection` + `SETTINGS`), `core/routes.test.ts` (its
  round-trip list enumerates sections by hand), `ui/settings/SubNav.tsx`
  (`settings('context', 'Context', 'Sessions')` after Attachments),
  `ui/settings/SettingsPage.tsx` (one arm).
- `core/wire/stream.ts` — `'context-changed'` in the `Frame` union and its decode
  case. **This lands in WU-4, not WU-5** (CTO blocker 8): until it exists, the
  gateway's frame decodes to `null` and `socket.ts` silently drops it, with
  `make check` still green because nothing guards union exhaustiveness.

**The page copy** (PM/Designer blocker 5) — from the requirements, at the slots
Attachments already uses:
matching how Attachments supplies its label/hint:

| Slot | Text |
|---|---|
| h2 | `Context` |
| purpose (`t-meta`) | `Warn when a session's context is nearly full.` |
| field label | `Warn at (% of the context window)` |
| hint | `From 1 to 100 percent. Default 80 percent.` |
| trailing note | `Warning: the session is at or above this share of the model's context window, once per session.` |

The last one is the only place in the product where a person learns what the number
means *and* that the warning fires once — without it the setting is an unexplained
integer. The field label matters for accessibility: Attachments gets its label from
`LIMIT_TEXT[k].label`, so an unnamed copy would leave an unlabelled control.

**Where the web line lands, stated properly.** The position is not chosen by the
frame. `reduce.ts:155` records `after` = the newest entry the client holds when the
frame arrives, and `notices.ts:24` places the line there. Combined with §4's
broadcast site (after the reply, before the wake-up), the line renders at the end of
the turn it belongs to. That mechanism belongs in the design because it is what makes
fact 3 of §4 load-bearing.

**The web line is ephemeral, and that is a real asymmetry.** The notice is not
stored, so a page loaded after the warning never shows it, while Signal and Telegram
keep their message. Because the mark is in memory too (§5), the reloaded page shows
a warned session with no evidence of it and no way to see it again. Consistent with
the approved "no persisted mark"; recorded so nobody rediscovers it as a bug.

**Legacy app unaffected:** an unknown `context-changed` frame is swallowed by
`lib/streamClient.ts`'s `default:` branch.

**Slim mode:** `SettingsMenu` renders flat labels with no group headings
(`SubNav.tsx:57-68`), so in a narrow window the menu reads `… Access, Attachments,
Context, Appearance`. "Context" still matches `[context]` and the h2 — and the
purpose line (above) is doing the disambiguating work there.

## 10. Work units

Each leaves the tree green. TDD: failing test first, per unit.

**`make check` is not the whole gate.** It is `build test lint frontend-test`
(`Makefile:34`), and `frontend-test` is `npm test` — pins, lint, vitest, **without**
`--coverage`. The gated `frontend-core` coverage (lines 90 / branches 76 / functions
86 / statements 86, `blockPRCreation: true`) is enforced only by `make coverage`
(`Makefile:54`). WU-5 must pass `make coverage`, not just `make check`.

### WU-1 — the `[context]` section and its resolver

**Files**: `src/Seal/Config/File.hs`, `test/Seal/Config/FileSpec.hs`.

**DoD**
- Absent section ⇒ `(80, [])`.
- `warn_at_percent = 60` ⇒ `(60, [])`.
- `0`, `101` ⇒ `(80, [one warning naming the key, the value and `1..100`])`.
- Round-trips through the bidirectional codec, with and without the section.
- `applyContextSettings`'s unknown-key refusal is WU-4's; a plain
  `Toml.table` ignores unknown keys by default, so asserting that here would be
  vacuous and is deliberately omitted.

**Commit**: `feat(config): add the [context] warn_at_percent section`

### WU-2 — the pure decision and sentence

**Files**: `src/Seal/Agent/ContextTruncation.hs` (added exports only),
`test/Seal/Agent/ContextTruncationSpec.hs`.

**DoD**
- Below the threshold ⇒ `Nothing`; **at** it and above ⇒ `Just` (boundary warns).
- Window `0` ⇒ `Nothing`, whatever the usage. No usage ⇒ `Nothing`.
- Threshold `0` or `101` ⇒ `Nothing` (defence in depth behind WU-1).
- **Rounding parity with the status bar**: `161000/200000 ⇒ 81`,
  `169000/200000 ⇒ 85`, `168200/200000 ⇒ 84`. These are the cases floor-division
  gets wrong.
- **Clamped**: `220000/200000 ⇒ 100`; `used == window ⇒ 100`.
- Compact figures, including the unit-promotion loop: `999 ⇒ 999`, `1000 ⇒ 1k`,
  `8200 ⇒ 8.2k`, `200000 ⇒ 200k`, `999960 ⇒ 1M`, `132005500 ⇒ 132M`,
  `529323900 ⇒ 529.3M`, `2500000000 ⇒ 2.5B`.
- The sentence is asserted by **exact `Text` equality** — one literal, which
  subsumes "no markdown".
- Property (bounded per AGENTS.md — `window` in `1..2_000_000`, `used` in
  `0..2*window`, so the suite stays sub-second): the percent is in `0..100`
  *because the clamp is specified*, and `renderContextWarning` never throws.

**Commit**: `feat(agent): decide and word the context-window warning`

### WU-3 — warn once, at turn end, on all three surfaces

**Files**: `src/Seal/Gateway/StreamBroker.hs` (`sbContextWarned`,
`markContextWarned`, named-field `newStreamBroker`), `src/Seal/Gateway/Broadcast.hs`
(`announceContextWarning`), `src/Seal/Core/TurnEngine.hs` (the release action),
`test/Seal/Gateway/StreamBrokerSpec.hs`, `test/Seal/Gateway/BroadcastSpec.hs`,
**`test/Seal/Gateway/SendSpec.hs`**.

**The insertion is guarded by a characterising test, written and green *before* the
insertion** (CTO blocker 9). Today `SendSpec.hs:925` asserts only
`statuses shouldSatisfy ("idle" \`elem\`)` — membership, not order. So:

- [ ] **First**, a test pinning the current order: exactly one `harness-status idle`
      activity, then exactly one `reply-delivered`, and exactly one `chSend` on the
      `notifyStop` path (no double delivery). Green before any change.
- [ ] Then insert, and that test still green — plus a new assertion that the
      context-warning frame comes **after** `reply-delivered` and **before**
      `synthetic turn` entries.

**DoD**
- First turn at or above ⇒ exactly one `BeEntryRecorded` whose JSON object is
  exactly `{id, role: "assistant", content}` with the **`direction` key absent**
  (not `null` — the frontend guard is `direction === undefined`, and JSON `null`
  would fail it and be dropped), and exactly one `chSend` of the same text.
- **The notice is not persisted** (security blocker 13): `entries.jsonl` gains no
  line, and the session's own `SESSION_GET` does not show it. This is the property
  that keeps the warning non-observable — otherwise context figures re-enter
  `conversation.jsonl`, which the model re-reads in full every turn.
- **A web-originated turn warns a subscribed channel** (requirement 2's real
  content): with a Telegram handle subscribed to a session, a turn started from the
  browser produces its `chSend`. Not merely "chSend was called".
- Second turn at or above ⇒ nothing. Turn below ⇒ nothing. Window `0` ⇒ nothing.
- Two concurrent claims for one session ⇒ exactly one wins (asserted directly on
  `markContextWarned`, since the release action is not under the session lock and
  this primitive is what makes overlapping cleanups harmless).
- **A reachable failure still delivers the reply**: an unreadable `config.toml`
  (which `announceContextWarning` logs and skips) leaves the turn completing and
  the reply fanned out. Not "a broker that throws" — `fanOut` catches every
  exception (`StreamBroker.hs:460-478`), so that item could never fail.
- A turn that asks a question and crosses the threshold delivers **both** the ask
  and the warning.

**Commit**: `feat(gateway): warn once when a session's context is nearly full`

### WU-4 — `/api/settings/context`, and the frame it emits

**Files**: `src/Seal/Gateway/ContextSettings.hs` (new, + `.cabal`),
`src-gateway-types/Seal/Gateway/Types/Stream.hs`, `src/Seal/Gateway/API.hs`,
`test/Seal/Gateway/ContextSettingsSpec.hs` (new, + `.cabal` + `test/Main.hs`),
`test/Seal/Gateway/ApiSpec.hs`, **`frontend/src/core/wire/stream.ts`** and
**`frontend/src/core/wire/stream.test.ts`**.

**DoD**
- `GET` ⇒ `{warnAtPercent, defaults: {warnAtPercent: 80}, bounds: {warnAtPercent: {min: 1, max: 100}}}`
  with an absent section.
- **`GET` with a file holding `0` ⇒ returns `80`** (the value in effect, not the
  file's raw value).
- `PUT {warnAtPercent: 60}` writes the section and the file reads back 60; the
  **response body is the full settings JSON**.
- `PUT {warnAtPercent: null}` removes the key.
- `PUT` with `0`, `101`, `60.5`, `"60"`, or an unknown key ⇒ refused with the range
  in the sentence, and the file unchanged.
- A successful `PUT` broadcasts one `BeChanged ChangedContext`, wire type
  `"context-changed"`. A refused one broadcasts nothing.
- **A sessionless `PUT` is refused** (security blocker 12) at the
  `gatewayApp`/access-control level — not below the middleware as
  `runApiTestLocal Nothing` does. A cross-origin `PUT` is refused 403 through
  `apiApp` (the origin half is already the precedent's own test,
  `AttachmentSettingsSpec.hs:118-133`).
  **Precedent exists**: `test/Seal/Gateway/AccessControlSpec.hs`,
  `ServerSpec.hs`, `MutationGuardSpec.hs` and `OriginGuardSpec.hs` all drive
  `gatewayApp` with a configured handle, so this is a known-shape test rather
  than new infrastructure.
- `GET` with an unreadable `config.toml` ⇒ 503 `settings_unreadable`.
- **The frontend decodes the new frame**: `'context-changed'` is in the `Frame`
  union and its decode case, with a `stream.test.ts` assertion — in this unit, so
  the gateway never emits a frame no client can read.

**Commit**: `feat(gateway): serve and save the context-warning threshold`

### WU-5 — the Context page, and one end-to-end run

**Files**: `frontend/src/core/api/context.ts` (new, + test),
`frontend/src/core/settings/context.ts` (new, + test),
`frontend/src/ui/settings/ContextPage.tsx` (new, + test),
`frontend/src/core/routes.ts`, `frontend/src/core/routes.test.ts`,
`frontend/src/ui/settings/SubNav.tsx`, `frontend/src/ui/settings/SettingsPage.tsx`,
`frontend/e2e/04-settings.spec.ts`, `frontend/e2e/fake-ollama.ts`.

**DoD**
- `/settings/context` parses to `{ page: 'settings', section: 'context' }`
  (`routes.test.ts`'s hand-written list gains it), and the menu lists Context under
  **Sessions** after Attachments.
- The page shows all four strings of §9, including the purpose line and the
  once-per-session note, and the field has a `<label>`.
- The value shown is the one in effect. Typing `0`, `101`, `abc` or leaving it empty
  shows a problem beside the field and Save is refused with that sentence — no
  request sent.
- A save sends `warnAtPercent` as a number and shows the saved value.
- A `context-changed` frame refetches; an unsaved draft raises `ChangedElsewhere`.
- An unsaved draft blocks leaving the page.
- A `settings_unreadable` answer renders "Seal can't read its settings file, so
  nothing was changed" (via `isSettingsUnreadable`, `core/api/client.ts:33`).
- **One e2e spec** (CTO blocker 10): create the session with a **table-known** model
  id, give `fake-ollama` a configurable `prompt_eval_count`, set the threshold via
  `PUT /api/settings/context`, then assert exactly one transcript line and none on
  the next turn. Necessary because the fixture as it stands can never warn —
  `FAKE_MODEL = 'fake:latest'` matches no window-table prefix (⇒ window 0) and the
  fake reports `prompt_eval_count: 10, eval_count: 20` (⇒ 30 tokens, below even the
  8192-token window). `04-settings.spec.ts:717-745` is the house style.
- **`make coverage` passes** (CTO blocker 11), not only `make check`.

**Commit**: `feat(web): a Context settings page for the warning threshold`

## 11. Risks and accepted degradations

- **One response-length early.** `input + output` rather than `input` alone (§3).
  Deliberate: the warning must agree with the visible status bar.
- **A CLI-only turn does not warn** (§4). Every in-scope turn runs in the gateway.
  If CLI support is ever wanted, the mark must move out of the web broker.
- **A restart can warn once more** (§5). Bounded at one per (session × process).
- **The web line is not stored**, so a reload loses it while Signal and Telegram
  keep theirs — and a reloaded page cannot tell the session already warned (§9).
- **An unknown-window model never warns**, even while the status bar shows a large
  `used` figure. Required (out of scope), but it will look like a bug to whoever
  meets it: the bar shows e.g. `383k used` with no percentage and no warning.
- **A turn that dies early can warn from the previous response's occupancy**
  (`sefTokensUsed` is the last *completed* response). The line stays truthful, but
  "This session is at 84%…" arriving under an error card reads oddly.
- **A file-level out-of-range value is invisible in the UI**: the resolver reports
  the default, so the page shows 80 and Reset reads as already-default. Same as
  Attachments today.
- **The out-of-range message is per-turn**, so it logs on every turn until fixed.
- **The window table is static** (`Providers/ContextWindow`). Pre-existing, shared
  with the status bar.
- **Vault-locked is irrelevant here**: this page reads no vault key, unlike
  Secrets/Providers/Channels, and neither does the warning path.
- **PRE-EXISTING, filed not fixed:** under `mode = "none"` a local same-UID process
  can `PUT /api/settings/context` (no `Origin` header from `curl`; `OriginGuard`
  documents this residual). Identical for `[attachments]` today.
- **PRE-EXISTING, filed not fixed:** the "no opcode touches `~/.seal/`" guarantee
  rests on a *name*-based check (`.seal` in `blockedNames`); under `SEAL_HOME` the
  path carries no `.seal` segment. Repo-wide, not this feature's doing.

## 12. Verification beyond unit tests

`make check` **and `make coverage`** green, then one manual run (`make serve`):

1. Web session, known-window model, a turn past 80% ⇒ one transcript line, placed
   after that turn's reply; no second line on the next long turn.
2. The same session from Telegram ⇒ the line as a message; the next long turn adds
   nothing.
3. A session followed by both Telegram and Signal ⇒ both receive it.
4. `[context] warn_at_percent = 10` ⇒ the next turn warns; the settings page shows 10.
5. Set 95 from the settings page ⇒ the next turn does not warn; the page shows 95
   after a reload.
6. Set `0` by hand ⇒ the default applies, the session log carries the out-of-range
   line, **and the settings page shows 80** (not 0).
7. A model with no table entry ⇒ never warns.
8. A background sub-agent completion pending at turn end ⇒ the warning still renders
   after *this* turn's reply, not after the synthetic turn's rows (§4 fact 3).

## 13. Rollback

Three independent pieces: WU-1+WU-4 (the setting; with no `[context]` section the
default 80 applies), WU-2+WU-3 (the warning), WU-5 (the page; the API staying while
the page goes is harmless, and the route 404s only if the API is reverted alone).
No stored data changes, so no migration to undo.
