# Context-window warning — Implementation plan

**Requirements**: `docs/superpowers/requirements/2026-12-06-context-window-warning-requirements.md`
(approved, five defaults recorded).
**Design**: `docs/superpowers/specs/2026-12-06-context-window-warning-design.md` (Rev 2, gate-cleared).
**Branch**: `web/context-window-warning` off `main` (`53bbd9c`).
**Closes**: issue filed with this plan.

## Gate status

### Operator decision required — requirement 8's "startup warning"
### Operator decision — RESOLVED: warn at startup too

Done-when 8 says an out-of-range `[context] warn_at_percent` falls back to the
default "with a startup warning naming the bad key". The same item also says the
behaviour should match "how an out-of-range `[attachments]` limit already
behaves" — and `[attachments]` has **no** startup warning (its resolver's warning
is returned at resolution time: logged per request at `Attachments.hs:88`, and
discarded at `AttachmentSettings.hs:73` — either way, never at boot, and nothing
under `src/Seal/Command/` resolves it).

**The operator resolved the disagreement in favour of the literal wording: warn at
startup as well.** So the plan emits it in both places, and each has its own DoD:

- **At boot** (WU-1 step 6): `Seal.Command.Serve.runServeMainInner` already holds
  `cfg` at `Serve.hs:223`, right where the existing config warnings are logged
  (`:219`). Log there, once, naming the key, the bad value and `1..100`.
- **Per turn** (WU-3 step 2): unchanged — the resolver still returns its warning
  and the turn end still logs it, so a value edited to be bad while the gateway
  runs is still reported without a restart.

This is an addition the requirements ask for but `[attachments]` does not do; it
is therefore also recorded as a deliberate divergence in the PR body.


Design gate: 5 reviewers, 2 rounds. Round 1 → 13 IN SCOPE blockers, 1 CONSTRAINT
CORRECTION (requirement 8's "startup" wording — three reviewers, independently),
2 PRE-EXISTING, **0 NEW REQUIREMENTS**. Rev 2 fixed all 13; round 2 confirmed
the arithmetic (verified numerically), the insertion ordering, and the test
harness precedent.

## Execution order

Five work units, strictly ordered by dependency:

```
WU-1 (config)  ──┬──▶ WU-3 (warn) ──┐
WU-2 (pure)    ──┘                  ├──▶ WU-5 (page + e2e)
                 WU-4 (route)  ─────┘
```

WU-1 and WU-2 are independent and may be done in either order. WU-3 needs both.
WU-4 needs WU-1 only. WU-5 needs WU-4 (the route) and WU-3 (something to observe).

**Each unit is independently green**: `make check` for WU-1..WU-4, and
`make check` **+ `make coverage`** for WU-5 (the frontend coverage gate is not
part of `make check`; see the design §10).

**Hotspot discipline.** The `.cabal` `exposed-modules`, the test-suite
`other-modules` and `test/Main.hs` are merge hotspots. They are touched by WU-4
only (one new module + one new spec), because Rev 2 folded WU-2's module into the
existing `Seal.Agent.ContextTruncation`. Rebase on `main` before each unit.

---

## WU-1 — the `[context]` section and its resolver

**Files**
- `src/Seal/Config/File.hs`
- `test/Seal/Config/FileSpec.hs`
- `src/Seal/Command/Serve.hs` (the boot-time warning only)
- `test/Seal/Command/ServeSpec.hs` (exists — carries the boot-warning case)

**No** `.cabal` change (no new module).

### The `dioptional` trap, and how this unit avoids it

`Toml.dioptional` **demotes a type mismatch to "absent"** — documented in this
tree at `Config/Migrate.hs:25` ("every key is `Toml.dioptional`, which demotes a
type mismatch to 'absent'") and again at `:261-262`. Every scalar key in
`runtimeConfigCodec` uses it (`File.hs:602,603,610,620-622,638-641`).

So the obvious shape —
`Toml.dioptional (Toml.table contextConfigCodec "context")` with
`Toml.dioptional (Toml.int "warn_at_percent")` inside — makes
`warn_at_percent = 60.5` decode as **`Right` with `rcContext = Nothing`**: the
gateway silently behaves as if `[context]` were absent, which is exactly the
"pretends the section was absent" outcome requirement 8 forbids. The outer
`dioptional` would swallow it a second time even if the inner key were
`Toml.required`, and no per-key warning could be produced either way, because the
resolver never sees the value.

**Mechanism — a presence probe at the AST level**, the same technique
`Migrate.hs:263+` uses for the one case the whole-config codec cannot express:

1. Keep `rcContext :: Maybe ContextFileConfig` **non-`dioptional`** at the table
   level is not possible without changing every caller; instead run a second,
   narrow codec over the same document to decide whether the section is
   *present but bad*:

   ```haskell
   -- | 'True' when @[context]@ is present in the document but does not decode —
   -- a value of the wrong type, or a key that is not a whole number.
   -- 'Toml.dioptional' demotes exactly this case to "absent", so it has to be
   -- asked at the AST level (the technique 'Seal.Config.Migrate' uses).
   contextSectionMalformed :: Toml.Toml -> Bool
   ```

   **Implement it as an AST leaf-type check, not a nested narrow codec.** A
   `dioptional`-wrapped probe re-swallows the very case it exists to catch, and a
   `required`-int probe cannot tell "absent section" from "present but empty".
   The composition needs both halves (precedent for the membership half is
   `Config/Security.hs:536`, `hasANode = HashMap.member (Toml.Piece name)
   (Toml.tomlTables toml)`):

   1. no `context` table ⇒ `False` (absent is fine);
   2. `context` table present but **no** `warn_at_percent` node ⇒ `False`
      (an empty `[context]` is a legitimate way to write "use the default");
   3. `warn_at_percent` present with a non-`Toml.Integer` `AnyValue` ⇒ `True`;
   4. otherwise ⇒ `False`.

   Spell the type **`Toml.TOML`**, matching `Config/Migrate.hs:246`
   (`translateRetiredMode :: Toml.TOML -> Toml.TOML`); `Toml.Toml` is not the
   name this tree uses.

2. `loadRuntimeConfig` already parses the document to a `Toml.Toml` before
   running the codec; when `contextSectionMalformed` is true it returns `Left`
   with a sentence naming the key and the expected whole number, the way a parse
   error does. A *valid* section still decodes through the ordinary
   `dioptional` path, so nothing else changes and no other key's tolerance is
   affected.

This is the one place the unit departs from a straight copy of the `[attachments]`
shape, and it is required by requirement 8's explicit "not a whole number"
clause. `[attachments]` has the same latent hole today (a `max_file_mb = 1.5` is
silently ignored) — recorded as PRE-EXISTING, not fixed here.

### Steps

1. **RED.** In `test/Seal/Config/FileSpec.hs` (the spec that already exercises
   `resolveAttachmentLimits` — *not* `ConfigSpec.hs`, which covers the legacy
   `Seal.Types.Config`), add a `describe "resolveContextThreshold"` with the DoD
   cases below. Watch them fail to compile.
2. Add to `Seal.Config.File`, beside the `[attachments]` block:

   ```haskell
   -- | The @[context]@ section: when to warn that a session's context is
   -- nearly full. Changed only by a person (the settings route or the file),
   -- never by an opcode.
   data ContextFileConfig = ContextFileConfig
     { cfcWarnAtPercent :: Maybe Int
     } deriving stock (Eq, Show)

   defaultWarnAtPercent :: Int
   defaultWarnAtPercent = 80

   warnAtPercentBounds :: LimitBounds
   warnAtPercentBounds = LimitBounds { _limitBounds_min = 1, _limitBounds_max = 100 }

   resolveContextThreshold :: RuntimeConfig -> (Int, [Text])
   ```

   `resolveContextThreshold` mirrors `resolveAttachmentLimits` exactly: `Nothing`
   → default, in-range → the value, out-of-range → the default plus a warning
   naming the key, the bad value and `1..100`.

3. `RuntimeConfig` gains `rcContext :: Maybe ContextFileConfig`; `ContextFileConfig`
   joins the export list; `runtimeConfigCodec` gains
   `Toml.dioptional (Toml.table contextConfigCodec "context") .= rcContext`; add
   `contextConfigCodec`.
4. **The startup warning.** In `Seal.Command.Serve.runServeMainInner`, where `cfg`
   is already in hand (`Serve.hs:223`) beside the existing config warnings
   (`:219`), resolve the threshold and `forM_` its warnings through
   `logIO logger WarningS . ls`. `[attachments]` is left alone: changing it is not
   this feature's business.
5. **GREEN.**

### DoD

- [ ] Failing tests first, observed red.
- [ ] Absent section ⇒ `(80, [])`.
- [ ] `warn_at_percent = 60` ⇒ `(60, [])`.
- [ ] `0` ⇒ `(80, [one warning])`; `101` ⇒ `(80, [one warning])`. The warning's
      text contains the key, the value and `1..100`.
- [ ] **A non-integral value is a decode error, not a range error.**
      `warn_at_percent = 60.5` (and `"60"`) ⇒ `loadRuntimeConfig` returns `Left`
      with the file's own diagnostics. That is requirement 8's "not a whole
      number" clause: the rest of the file is not silently ignored *and* the
      gateway does not pretend the section was absent.
- [ ] **The `dioptional` trap is asserted both ways**: a *valid* `[context]`
      section still returns `Right` (the probe does not reject a good file), and
      an absent section still returns `Right` with `rcContext = Nothing` (the
      probe does not invent one).
- [ ] `contextSectionMalformed` asserted directly: present-but-bad ⇒ `True`;
      absent ⇒ `False`; valid ⇒ `False`; and a malformed **other** section
      (`[attachments] max_file_mb = 1.5`) ⇒ `False`, proving the probe is scoped
      to `[context]` alone.
- [ ] **An empty `[context]` table ⇒ `False`** (present with no
      `warn_at_percent` is a legitimate "use the default", not a malformed
      section). Without this case a `required`-leaf implementation would reject a
      file it must accept.
- [ ] **Startup warning (requirement 8, literal).** A file holding
      `warn_at_percent = 0` logs one warning at boot naming the key, the value and
      `1..100`, **before any turn runs**. A valid file logs nothing at boot. An
      absent section logs nothing at boot.
- [ ] An out-of-range value does **not** stop the gateway from starting (a
      warning, not an error — unlike `security.toml`).
- [ ] The codec round-trips both with and without the section (it is
      bidirectional, so both directions are asserted).
- [ ] `hlint` clean; `make check` green.

**Note:** an unknown key inside `[context]` is deliberately *not* asserted here —
`Toml.table` ignores unknown keys by default, so such a test would pass with zero
implementation. The refusal of an unknown key belongs to `applyContextSettings`
(WU-4), where it is real.

**Commit**: `feat(config): add the [context] warn_at_percent section`

---

## WU-2 — the pure decision and its sentence

**Files**
- `src/Seal/Agent/ContextTruncation.hs` (additions to the export list + body)
- `test/Seal/Agent/ContextTruncationSpec.hs`

**No** `.cabal` change — the module and its spec already exist and are registered.
This is the Rev 2 decision (design §6): a pure, IO-free, `AgentEnv`-free module
whose header already reads "Pure context window management".

### Steps

1. **RED.** Add a `describe "contextWarning"` to `ContextTruncationSpec.hs` with
   the DoD cases. Watch it fail to compile.
2. Add:

   ```haskell
   -- | What one turn's context use came to. The two figures travel together
   -- so a caller cannot transpose them: both are Ints, and -Wall cannot see
   -- a swap between two same-typed positional arguments.
   data ContextOccupancy = ContextOccupancy
     { _contextOccupancy_used   :: !Int
     , _contextOccupancy_window :: !Int
     } deriving stock (Eq, Show)

   data ContextWarning = ContextWarning
     { _contextWarning_percent :: !Int   -- ^ 0..100, rounded half up, clamped
     , _contextWarning_used    :: !Int
     , _contextWarning_window  :: !Int
     } deriving stock (Eq, Show)

   contextWarning :: Int -> Maybe ContextOccupancy -> Maybe ContextWarning
   renderContextWarning :: ContextWarning -> Text
   ```

3. Percentage: `min 100 ((2 * used * 100 + window) div (2 * window))`. The doubled
   form is exact half-up for any window (design §6); the clamp handles the reachable
   `used > window` case.
4. Compact figures: one decimal below 1000 of a unit, none at or above, with
   unit promotion `k → M → B`, matching `compactCount`
   (`frontend/src/core/sessions/model.ts:19-29`).
5. The sentence is one `Text` with no markdown.
6. **GREEN.**

### DoD

- [ ] Failing tests first, observed red.
- [ ] Below the threshold ⇒ `Nothing`; **at** it and above ⇒ `Just`.
- [ ] Window `0` ⇒ `Nothing`; no usage (`Nothing`) ⇒ `Nothing`.
- [ ] Threshold `0` or `101` ⇒ `Nothing` (defence in depth behind WU-1).
- [ ] **Rounding parity with the status bar**: `161000/200000 ⇒ 81`,
      `169000/200000 ⇒ 85`, `168200/200000 ⇒ 84`, `2000/3000 ⇒ 67`. These are the
      cases floor division got wrong.
- [ ] **Clamped**: `220000/200000 ⇒ 100`; `used == window ⇒ 100`.
- [ ] Compact figures, including unit promotion: `999 ⇒ "999"`, `1000 ⇒ "1k"`,
      `8200 ⇒ "8.2k"`, `200000 ⇒ "200k"`, `999960 ⇒ "1M"`,
      `132005500 ⇒ "132M"`, `529323900 ⇒ "529.3M"`, `2500000000 ⇒ "2.5B"`.
- [ ] The sentence by **exact `Text` equality** against one literal (subsumes
      "no markdown").
- [ ] One bounded property (`window` in `1..2_000_000`, `used` in `0..2*window`):
      the percent is in `0..100`, and `renderContextWarning` never throws.
- [ ] Suite stays sub-second.
- [ ] `make check` green.

**Commit**: `feat(agent): decide and word the context-window warning`

---

## WU-3 — warn once, at turn end, on all three surfaces

**The pure decision and the delivery split.** Two homes, and the split is forced by
an import cycle, not by taste:

| Function | Home | Signature |
|---|---|---|
| `announceContextWarning` | **`Seal.Core.TurnEngine`** | `TurnDeps -> SessionMeta -> IO ()` |
| `contextWarningNotice` | `Seal.Gateway.Broadcast` | `SessionId -> Text -> IO ()` |

`TurnEngine.hs:94` already imports `Seal.Gateway.Broadcast`, and `Broadcast` cannot
name `TurnDeps` (defined in `TurnEngine`, `:418`) without closing that loop — which
is why every existing `Broadcast` announce takes `Maybe StreamBroker`
(`broadcastReplyDelivered :126`, `announceAgentWrites :222`). So the decision and
the fan-out live in `TurnEngine` (beside `fanoutLastReply`, `:1240`, which has the
same `ReplyRegistry`/broker/paths shape), and `Broadcast` gains only the
broker-facing emit.

**Files**
- `src/Seal/Gateway/StreamBroker.hs` — `sbContextWarned`, `markContextWarned`,
  `newStreamBroker` rewritten with named fields
- `src/Seal/Gateway/Broadcast.hs` — `contextWarningNotice` (broker only, no `TurnDeps`)
- `src/Seal/Core/TurnEngine.hs` — `announceContextWarning` + the one call in the
  bracket release action
- `test/Seal/Gateway/StreamBrokerSpec.hs`
- `test/Seal/Gateway/BroadcastSpec.hs` — the emit's wire shape
- `test/Seal/Gateway/SendSpec.hs`

**No** `.cabal` change.

### Steps — the characterising test comes first

1. **RED (characterising, before any change).** In `SendSpec.hs`, pin the order
   that exists today. Today's coverage is membership-only
   (`statuses shouldSatisfy ("idle" \`elem\`)`, `:925`). The new test asserts, for
   a turn that completes: exactly one `harness-status idle` activity, then exactly
   one `reply-delivered`, and exactly one `chSend` on the `notifyStop` path (no
   double delivery). It must be **green before the insertion** — it describes
   existing behaviour, so it will pass immediately; that is correct, and its value
   is that it fails if the insertion reorders anything.

   The harness exists but two defaults must be overridden, or the test would
   silently observe nothing:

   - `mkSendDepsWith` builds a real `ReplyRegistry` (`testReplies`, `:334`,
     assigned at `:372`); `replySubscribe` a recording `ChannelHandle` (the shape
     in `Session/LockSpec.hs:26-32`) to capture the `chSend`.
   - **`sdBroker` is `Nothing` by default** (`:366`). Set it to `Just broker` with
     a `subscribe`d subscriber, or every activity assertion sees an empty list and
     passes vacuously.
   - Use a model whose window is known (`llama3`-prefixed ⇒ 8192) so WU-3's window
     guard does not short-circuit before the assertions.

2. **RED (the feature).** Add the warning cases below; watch them fail.
3. `StreamBroker`: add `sbContextWarned :: TVar (Set SessionId)` and rewrite
   `newStreamBroker` to name its fields (a 12th positional `<*>` is one off-by-one
   from a silently wrong field).

   ```haskell
   -- | Claim the once-per-session warning. 'True' only for the caller that
   -- claimed it: the check and the insert are one STM transaction. The bracket
   -- release action is not under 'withSessionLock' (only its body is), so two
   -- cleanups for one session can overlap; this is what makes them harmless.
   markContextWarned :: StreamBroker -> SessionId -> IO Bool
   ```

4. `TurnEngine.announceContextWarning :: TurnDeps -> SessionMeta -> IO ()`,
   wrapped so every step logs and skips on failure:
   1. `loadRuntimeConfig`; on `Left`, log one fixed sentence and stop (never apply
      a silent default — that would contradict a settings page answering 503).
   2. `resolveContextThreshold`, logging its warning if any.
   3. **Stop unless `tdBroker td` is `Just broker`** — the gate design §4 and §11
      require, and the one `Maybe` that makes a CLI/TUI turn structurally unable
      to warn (`tdBroker = Nothing` at `Cli.hs:288,350,385`).
   4. Stop unless `modelContextWindow (smModel meta) > 0`.
   5. `sessionEntryFactsFast`; stop unless `sefTokensUsed` is `Just`.
   6. `contextWarning`; stop unless `Just`.
   7. `markContextWarned`; stop unless it claimed.
   8. `contextWarningNotice broker sid sentence` (web notice) and
      `replyFanout (tdReplies td) sid sentence` (the channels).

   The call site has `td`, `sid`, `paths`, `sessionDirPath` in scope but **not**
   `meta`. So the release action first does
   `m <- readSessionMeta paths sid` (already exported by `Seal.Session.Meta`) and
   calls the function only for `Just meta` — a session with no `session.json` has
   no model to measure against.
5. `Broadcast.contextWarningNotice :: SessionId -> Text -> IO ()` emits a
   `BeEntryRecorded` whose object is exactly
   `{ "id": "context-warning-" <> sid, "role": "assistant", "content": sentence }` —
   **the `direction` key absent, not `null`** (the frontend guard is
   `direction === undefined`; JSON `null` fails it and the frame is dropped).

   There is **no named helper to copy** here: the host-key precedent is an inline
   construction inside `Seal.Gateway.Send` (`Send.hs:374`, `for_ broker $ \b ->
   broadcast b (BeEntryRecorded sid (object …))`), not a `Broadcast` function.
   `Broadcast` already imports everything the new function needs
   (`SessionId` at `:63`, `Text`, `object`/`.=` from `Data.Aeson`,
   `broadcast`/`BrokerEvent` from `StreamBroker`), so it is a fresh four-line
   function in the module's existing style — `for_ mBroker` and no-op on
   `Nothing`, like its neighbours.
6. The channel side is `replyFanout (tdReplies td) sid sentence`, called from
   `TurnEngine` where the registry is in scope.
7. In `TurnEngine`, insert the call **inside the bracket release action**, after
   the `fanoutLastReply`/`broadcastReplyDelivered` block and **before**
   `for_ (tdOnTurnEnd td)`. Design §4 states all three constraints; do not move it.
8. **GREEN.**

### DoD

- [ ] The characterising ordering test is green **before** the change and still
      green after, plus a new assertion that the warning frame comes after
      `reply-delivered` and before the synthetic turn's entries.
- [ ] First turn at or above ⇒ exactly one `BeEntryRecorded` with the exact JSON
      shape above and **no `direction` key**, and exactly one `chSend` of the same
      text.
- [ ] **The notice is not persisted**: `entries.jsonl` gains no line, and the
      session's `SESSION_GET` does not show it. This is what keeps the warning
      non-observable — otherwise context figures re-enter `conversation.jsonl`,
      which the model re-reads in full every turn.
- [ ] **A web-originated turn warns a subscribed channel**: with a Telegram
      `ChannelHandle` subscribed (`replySubscribe`), a turn started from the web
      path produces its `chSend`.
- [ ] Second turn at or above ⇒ nothing. Turn below ⇒ nothing. Window `0` ⇒ nothing.
- [ ] **Requirement 6 joined**: with `[context] warn_at_percent = 60` in the
      session's config path, a turn at 65% warns and a turn at 55% does not — one
      test that exercises the resolver **through** the decision, so an
      implementation that hardcoded 80, or read the wrong field, fails.
- [ ] **Requirement 3, both surfaces**: a turn below the threshold produces **no**
      `BeEntryRecorded` and **no** `chSend` (named separately, so a silent frame
      cannot slip through).
- [ ] **Requirement 2, both kinds**: with a Telegram *and* a Signal handle
      subscribed to one session, a single turn produces exactly one `chSend` each
      (the two-kind shape of `Session/LockFocusSpec.hs:77-79`).
- [ ] **The `tdBroker` gate**: `runSessionTurn` with `tdBroker = Nothing` warns
      nothing and raises nothing (the CLI path).
- [ ] Two claims for one session ⇒ exactly one `True` (asserted directly on
      `markContextWarned`). **Concurrency, not just sequencing**: two *concurrent*
      claims (`concurrently`) ⇒ exactly one `True`. Two sequential calls would
      also pass a non-atomic check-then-act, so the sequential form does not test
      the STM design.
- [ ] **A reachable failure still delivers the reply**: an unreadable
      `config.toml` leaves the turn completing and the reply fanned out. (Not "a
      broker that throws": `fanOut` catches every exception at
      `StreamBroker.hs:460-478`, so that could never fail.)
- [ ] A turn that asks a question and crosses the threshold delivers both the ask
      and the warning.
- [ ] `make check` green.

**Commit**: `feat(gateway): warn once when a session's context is nearly full`

---

## WU-4 — `/api/settings/context` and the frame it emits

**Files**
- `src/Seal/Gateway/ContextSettings.hs` (new)
- `src-gateway-types/Seal/Gateway/Types/Stream.hs` — `ChangedContext`
- `src/Seal/Gateway/API.hs` — two arms, two handlers
- `frontend/src/core/wire/stream.ts` + `frontend/src/core/wire/stream.test.ts`
  (**this unit, not WU-5** — otherwise the gateway ships a frame no client decodes)
- `seal-harness.cabal` — `exposed-modules` (library)
- `test/Seal/Gateway/ContextSettingsSpec.hs` (new) — `other-modules` + `test/Main.hs`
- `test/Seal/Gateway/ApiSpec.hs`

### Steps

1. **RED.** `ContextSettingsSpec.hs`: the JSON shape, the resolved-value case, the
   refusals, the broadcast, the 503. `stream.test.ts`: the `'context-changed'`
   decode. Watch both fail.
2. `Seal.Gateway.ContextSettings`, a near-copy of `AttachmentSettings` with one
   `Setting`: `contextSettingsJson` returns the **resolved** value
   (`fst (resolveContextThreshold cfg)`), the defaults and the bounds;
   `applyContextSettings` refuses an unknown key, accepts `null`, refuses
   out-of-range and non-integral values with the range in the sentence.
3. `ChangedArea` gains `ChangedContext`; `changedFrameType` → `"context-changed"`.
4. Two `dispatchApi` arms beside the attachment ones, both handlers through
   `withReadableConfig` (503 `settings_unreadable`), the PUT re-applying inside
   `updateRuntimeConfig` and returning the full JSON.
5. `frontend/src/core/wire/stream.ts`: the union member and the decode case.
6. **GREEN.**

### DoD

- [ ] Failing tests first, observed red.
- [ ] `GET` ⇒ `{warnAtPercent: 80, defaults: {warnAtPercent: 80}, bounds: {warnAtPercent: {min: 1, max: 100}}}`
      with an absent section.
- [ ] **`GET` with a file holding `0` ⇒ `warnAtPercent: 80`** (the value in effect).
- [ ] `PUT {warnAtPercent: 60}` writes the section, the file reads back 60, and the
      **response body is the full settings JSON**.
- [ ] `PUT {warnAtPercent: null}` removes the key.
- [ ] `PUT` with `0`, `101`, `60.5`, `"60"`, or an unknown key ⇒ refused naming the
      range; the file unchanged.
- [ ] A successful `PUT` broadcasts exactly one `BeChanged ChangedContext`; a
      refused one broadcasts nothing.
- [ ] **A sessionless `PUT` is refused** at the `gatewayApp`/access-control level
      (precedent: `AccessControlSpec.hs`, `ServerSpec.hs`); a cross-origin `PUT` is
      refused 403 through `apiApp`.
- [ ] `GET` with an unreadable `config.toml` ⇒ 503 `settings_unreadable`.
- [ ] `'context-changed'` decodes in `stream.test.ts`; an unknown `what` still fails
      cleanly.
- [ ] `expectedRouteCount` unchanged at 93 (no GADT constructor was added).
- [ ] `make check` green.

**Commit**: `feat(gateway): serve and save the context-warning threshold`

---

## WU-5 — the Context page, and one end-to-end run

**Files**
- `frontend/src/core/api/context.ts` (new) + `context.test.ts`
- `frontend/src/core/settings/context.ts` (new) + `context.test.ts`
- `frontend/src/ui/settings/ContextPage.tsx` (new) + `ContextPage.test.tsx`
- `frontend/src/core/routes.ts` + `routes.test.ts`
- `frontend/src/ui/settings/SubNav.tsx`, `ui/settings/SettingsPage.tsx`
- `frontend/e2e/04-settings.spec.ts`, `frontend/e2e/fake-ollama.ts`

### Steps

1. **RED.** The core tests (problem sentences, drift, refusal), the page test
   (the copy, the label, the disabled Save), `routes.test.ts`'s section round-trip.
2. `core/api/context.ts` and `core/settings/context.ts`: copy
   `attachments.ts`/`attachments` settings with one field. **No shared
   limits-source** — Attachments has one only because every composer reads it; the
   threshold has exactly one consumer.
3. `ContextPage.tsx`: copy `AttachmentsPage.tsx`, one field, with all five copy
   slots from design §9.
4. Menu + section + route.
5. The e2e spec: a table-known model id, a configurable `prompt_eval_count` in
   `fake-ollama`, the threshold set through the API, then one transcript line and
   none on the next turn.

   **Name the model id explicitly: `llama3-e2e`.** It hits the `"llama3"` prefix
   arm (`ContextWindow.hs:25`) ⇒ window **8192**, the smallest in the table and
   therefore the cheapest to cross. At the default 80% that needs ≥ 6554 usage
   tokens, so the fixture's usage override must exceed that.

   The fixture needs two small changes, both verified against the file:

   - `startFakeOllama(port, delayMs)` currently hardcodes
     `prompt_eval_count: 10, eval_count: 20` (`fake-ollama.ts:151`) — that is 30
     tokens, below even the smallest window (8192). Add an optional third option
     (e.g. `{ usage: { prompt, eval } }`) defaulting to today's numbers, so every
     existing spec is unaffected.
   - `/api/tags` advertises only `FAKE_MODEL = 'fake:latest'` (`:12,122`), which
     matches no window-table prefix ⇒ window `0` ⇒ never warns. The chat handler
     already echoes `FAKE_MODEL` back regardless of what was asked for, so the
     spec can name a table-known id on the *session* (`POST /api/sessions/new`
     with `model`) without the fake having to change — but assert the session's
     model reads back as `llama3-e2e`, or the window guard silently wins.
6. **Write a non-default threshold** (e.g. 10) through
   `PUT /api/settings/context` before the turn, so the spec proves a *changed*
   value takes effect without a restart (requirement 7's "no restart" clause)
   instead of accidentally re-proving the default 80.
7. **GREEN**, then **`make coverage`**.

### DoD

- [ ] Failing tests first, observed red.
- [ ] `/settings/context` parses to `{ page: 'settings', section: 'context' }` and
      appears in `routes.test.ts`'s hand-written list.
- [ ] The menu lists **Context** under **Sessions** after Attachments.
- [ ] The page shows all five copy slots, and the field has a `<label>`:
      - h2 `Context`
      - `Warn when a session's context is nearly full.`
      - label `Warn at (% of the context window)`
      - hint `From 1 to 100 percent. Default 80 percent.`
      - `Warning: the session is at or above this share of the model's context window, once per session.`
- [ ] The value shown is the one **in effect**; Reset is disabled when already at
      the default.
- [ ] Typing `0`, `101`, `abc`, or leaving it empty shows a problem beside the
      field and Save is refused with that sentence — no request sent.
- [ ] A save sends `warnAtPercent` as a number and shows the saved value.
- [ ] A `context-changed` frame refetches; an unsaved draft raises
      `ChangedElsewhere`.
- [ ] An unsaved draft behaves exactly as on Attachments and no more:
      `useLeaveGuard(draft !== undefined)` — the `beforeunload` guard, which
      `AttachmentsPage.tsx:20` already uses (`useLeaveGuard.ts:4-10`) — plus the
      "Kept in this browser tab if you leave the page" note. **No in-app
      navigation `window.confirm`**: that exists only on
      Secrets/Providers/Access/Repositories/Machines/Channels, not on Attachments,
      and the requirements do not ask for it.
- [ ] A `settings_unreadable` answer renders "Seal can't read its settings file, so
      nothing was changed".
- [ ] **One e2e spec**: with a table-known model and a configured
      `prompt_eval_count`, a turn past the threshold produces exactly one transcript
      line, and the next turn produces none.
- [ ] `make check` green **and `make coverage` green**.

**Commit**: `feat(web): a Context settings page for the warning threshold`

---

## Verification beyond the suite

`make check` + `make coverage` green, then one manual run of `make serve`:

1. Web session, known-window model, a turn past 80% ⇒ one transcript line after
   that turn's reply; no second line on the next long turn.
2. The same session from Telegram ⇒ the line as a message; the next long turn adds
   nothing.
3. A session followed by both Telegram and Signal ⇒ both receive it.
4. `[context] warn_at_percent = 10` ⇒ the next turn warns; the page shows 10.
5. Set 95 from the page ⇒ the next turn does not warn; the page shows 95 after a
   reload.
6. Set `0` by hand ⇒ the default applies, the session log carries the out-of-range
   line, **and the page shows 80** (not 0).
7. A model with no table entry ⇒ never warns.
8. A background sub-agent completion pending at turn end ⇒ the warning still renders
   after *this* turn's reply, not after the synthetic turn's rows.
9. A turn that asks a question and crosses the threshold ⇒ **both** the question
   and the warning arrive (requirement 9).
10. Start the gateway with `warn_at_percent = 0` in the file ⇒ the out-of-range
    line appears in the **boot** output, before any turn (requirement 8).

**The PR is not ready for review until a human has run steps 1–3 and 9** (web,
Telegram, Signal, and the ask+warning turn). "The tests pass" is a different claim.

## Rollback

Three conceptual pieces — the setting (WU-1 + WU-4), the warning (WU-2 + WU-3) and
the page (WU-5) — but they are **dependency-ordered, not independent**: WU-3 and
WU-4 both import `resolveContextThreshold`/`ContextFileConfig` from WU-1, so the
setting cannot be reverted while the warning stands. Revert in reverse order
(WU-5 → WU-4 → WU-3 → WU-1). There is no *file* overlap between the pieces, and no
stored data changes, so no migration to undo — which is the property that matters.
