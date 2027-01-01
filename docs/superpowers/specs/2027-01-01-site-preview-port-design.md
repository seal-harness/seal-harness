# Static site preview port — Design

**Status**: **APPROVED** — Design Review Gate, all five reviewers (Architect,
Security, Product, Designer, CTO) after 5 rounds + confirmations; gate record
`2027-01-01-site-preview-port-gate.md`. Rev 8: round-5 wording/template fixes.
**Branch**: `feat/site-preview-port` (to create)
**Requirements**: `docs/superpowers/requirements/2027-01-01-site-preview-port-requirements.md` (frozen)
**Amends** `docs/superpowers/requirements/2026-12-22-file-explorer-static-site-preview-requirements-amendments.md` A6 by adding the listener's port rule (A7, recorded after gate approval).

## 0. Triage log

### Round 1 (rev 1 → rev 2; Designer and CTO → rev 3)

All five reviewers hit the 600 s sub-agent timeout without returning a verdict; their
working transcripts were read and the findings below are theirs.

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | `fellBack = boundPort /= head plan` is wrong for the gateway-on-65535 plan `[0]`: `boundPort /= 0` is always true, so every boot logs `port 0 is already in use` | Architect | IN SCOPE | §4 — the outcome is carried explicitly (`PreviewBind` / `PreviewBindError`), never a computed diff |
| 2 | No error discrimination: any bind failure would fall through and log "already in use", which is false | Architect | IN SCOPE | §4 — `isAlreadyInUseError` (measured: true for macOS `resource busy`) decides whether the message says "already in use" |
| 3 | The pinned-port failure is thrown as `userError` inside the fork, so `Serve.hs:1073`'s `show e` renders `user error (…)` | Product | IN SCOPE | §4 — `runPreviewOrigin` catches its own typed error and logs the line itself; Serve's catch stays for unexpected exceptions |
| 4 | Missed compile sites: **positional** `PartialGatewayConfig` constructors at `test/Seal/Command/AccessControlSpec.hs:262` and `:289` | Architect | IN SCOPE | §6 — in the arity list (13 fields after the change) |
| 5 | `seal access-control configure` refusing an equal-ports pair is a new user-facing refusal | Product | NEW REQUIREMENT | **Declined** — no refusal, no warning (§3.1) |
| 6 | `seal access-control status` / `printConfigure` say nothing about the preview port | Product | OUT OF SCOPE | §5 — recorded |
| 7 | `socketPort` pattern-matches `SockAddrInet`, so an IPv6 `host` fails the bind | Architect | PRE-EXISTING | §5 — issue to file |
| 8 | Pinning `preview_port` in the e2e fixture is a `freePort()` TOCTOU and pins the path Hspec already covers | CTO | IN SCOPE | §6 — stride the worker gateway ports (`BASE + 1 + 2i`) |
| 9 | `preview_port = "8444"` demotes to `Nothing` → default | Security | CONSTRAINT CORRECTION | §3.1 — refused as unreadable? **open, see §0 round 2 #9** |
| 10 | `gatewayKeys` omits four keys the codec reads | Security | PRE-EXISTING | §2 — issue to file |
| 11 | "Pinning the port makes the preview origin a predictable LAN target" | Security | CONSTRAINT CORRECTION | §7 |
| 12 | `preview_port` reaches `security.toml` through the legacy-migration path | Security | PRE-EXISTING | §2 — same exposure as `host`/`port` |
| 13 | The out-of-range message carries no fix line; for `0` the fix is "remove the key" | Designer | IN SCOPE | §3 |
| 14 | No row for **default, `port+1` fails for another reason** (e.g. gateway `port = 79` → 80 privileged) | Designer | IN SCOPE — **but see round 2 #4** | §4 |
| 15 | `configure --port N` can write a pair the next boot refuses and prints nothing | Designer | IN SCOPE | **reversed in round 2** — new behaviour, declined (§0 r2 #8) |
| 16 | Export lists are never named | CTO | IN SCOPE | §5 |
| 17 | Citation error: `Server.hs:51` / `Send.hs:162` are import lines | CTO | IN SCOPE | §4 — corrected to `Server.hs:69`, `:316-323` |
| 18 | "one call site" is false — the test helper also calls it | CTO | IN SCOPE | §4 |
| 19 | TDD: a new `PartialGatewayConfig` field does not compile until every literal is fixed | CTO | IN SCOPE | §8 |
| 20 | The fallback log specimen is wrapped in markdown; say it is one log record | Designer | IN SCOPE | §4 |
| 21 | "Link offered but dead" behind a firewall | Designer | CONSTRAINT CORRECTION | §7 — out of scope by the requirements |

### Round 2 (rev 3 → rev 4)

Architect, Security, Product and Designer all returned **CHANGES REQUIRED**. CTO's
round-2 verdict was still pending when rev 4 was written.

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | The fallback's OS-chosen port is never checked against `gcPort`. The preview fork runs **before** `runGateway` binds (`Serve.hs:1069` vs `:1089`), so if `port+1` is taken and the kernel hands out the still-free `gcPort`, the preview listener takes the gateway's port and `runGateway` then fails to bind | Security | IN SCOPE (blocker) | §4 — after `socketPort`, a bound port equal to `gcPort` is closed and the `0` bind retried (bounded retry); test added |
| 2 | "default, `port+1` fails for another reason → no fallback" contradicts the frozen requirement twice: "If that port cannot be bound (already in use, or there is no port + 1 …) the preview origin falls back to an OS-chosen port and keeps serving" and "Only the default (port + 1) falls back" | Architect, Security, Product, Designer | CONSTRAINT CORRECTION | §4 — **the default falls back on any bind failure**; only an explicitly set `preview_port` is pinned. My round-1 #14 was a narrowing the requirements do not allow |
| 3 | §4's signatures cannot compile under `-Werror`: `runPreviewOrigin` drops `host` while `bindPreviewSocket` still needs it; `previewPortPlan :: GatewayConfig -> [Int]` gives `bindPreviewSocket` no way to receive `cfg`; `SitePreviewOrigin.hs` imports no logger module | Architect | IN SCOPE | §4 — exact signatures and the new import stated |
| 4 | No carrier for the failed port: `bindPreviewSocket` "re-throws" an `IOException` that does not contain the port, so the pinned-taken row cannot say `port 8444 is already in use` | Architect | IN SCOPE | §4 — a typed `PreviewBindError = PreviewPortInUse Int \| PreviewBindFailed IOException` replaces the bare throw |
| 5 | The WU-1/WU-2 split leaves `Serve.hs:1071` and the test helper uncompilable between them (`-Werror`) | Architect | IN SCOPE | §8 — WU-1 and WU-2 are **one** commit |
| 6 | No test that the mint's `url`/`origin` (`API.hs:4807-4811`) or `/api/health`'s `previewOrigin` (`API.hs:414,428`) carries the fallback port (Done-when #1, #2) | Product | IN SCOPE | §6 — one assertion each |
| 7 | Done-when #5's boot refusal has only the pure cases; the wiring into `Serve.hs:293` is unasserted — a refusal never called looks identical to done | Product | IN SCOPE | §6 — a `ServeWiringSpec.hs`-style call-site assertion |
| 8 | §3.1's `printHints` warning is new user-facing stderr output on a path the requirements describe only as "preserves `preview_port`" | Product | NEW REQUIREMENT | **Declined** — the warning is dropped; §3.1 says only that configure preserves the key and the next `seal serve` refuses (§3) |
| 9 | `preview_port = "8444"` demotes to `Nothing` → default → possibly a fallback port: an explicitly set value silently replaced, against the Constraints bullet | Product | CONSTRAINT CORRECTION | §3.1 — **refused**: `previewPortConfigError` cannot see an unreadable value (`Toml.dioptional` has already demoted it), so the refusal has to be a codec-level default change. See §3.1 — flagged to the operator, not decided here |
| 10 | §3.1's warning message was meta-commentary, wrapped across two lines, misdescribed its trigger, named keys unqualified; `printHints` citation off by one (`:564` → `:565`) | Designer | IN SCOPE | moot — the warning is declined (§0 r2 #8) |
| 11 | §3 message 1 shows a literal `(got 0)`; nothing requires the offending value to be interpolated | Designer | IN SCOPE | §3 — the message interpolates the value; §6 asserts the value is in the text |
| 12 | §4 row 4 splices raw `IOException` text into an operator sentence | Designer, Product | IN SCOPE | §4 — the condition is named in words (as `gatewayHostError`/`tlsConfigError` do); no `show` of an `IOException` in any new message |
| 13 | Pinned-port failure for a non-"in use" error logs no key name or fix hint, unlike the in-use case | Product | IN SCOPE | §4 — every failure line is the same two-sentence shape |
| 14 | §3.1 claims "warned at the moment of the action" but the legacy migration path can also move an equal pair | Security | IN SCOPE | moot — the warning is declined (§0 r2 #8); §5 states the boot refusal is the only gate |
| 15 | Two "issue to file" items have no issue number, and Done-when #8 (manual run against a real gateway) has no step | Product | PRE-EXISTING + IN SCOPE | §8 — the manual run is WU-5's last step; the issues are filed with this PR |
| 16 | WU-1 sets `sampleSecurityConfig` to `Just 8444`, which turns `TemplatesSpec`'s leaf-key guard red until `config/templates/security.toml` gains `preview_port` — and the template was scheduled in WU-3, so WU-1 cannot end green | CTO | IN SCOPE | §8 — the template line moves into WU-1 |
| 17 | The "privileged port" test (`gcPreviewPort = Just 80` / `Just 1`, `gcPort = 79`) is platform-dependent: as root (containers) or where a build permits privileged ports, the bind **succeeds** and the arm is never exercised | CTO | IN SCOPE | §6 — a deterministic non-in-use failure instead: a bind to a non-local address (`192.0.2.1` → measured `unsupported operation`, `isAlreadyInUseError == False`); the privileged-port case becomes a second, gated specimen |
| 18 | "`ConfigSpec.hs:73,81,91`" is ambiguous — two modules share the name (`test/Seal/ConfigSpec.hs`, `test/Seal/Gateway/ConfigSpec.hs`) | CTO | IN SCOPE | §6 — every site written module-qualified |
| 19 | Stale comments after the e2e stride: `frontend/e2e/fixtures.ts:8-9` and `frontend/playwright.config.ts:7` both say "SEAL_E2E_PORT + 1 + its slot" | CTO | IN SCOPE | §6 — both comments updated with the stride |
| 20 | `test/Main.hs` needs no edit if no new module is created — neither stated nor checked | CTO | IN SCOPE | §6 — stated (all five specs already registered, `test/Main.hs:363,453,620-622`) |

### Round 3 (rev 5 → rev 6)

All five returned **CHANGES REQUIRED** again; everything below is a small,
local fix, and the round-2 constraint conflict (#9) is now closed by the
operator's decision.

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | The §6 fallback specimen for a non-"in use" default bind failure cannot pass: `gcHost = 192.0.2.1` fails for the `0` bind too (same host), and `gcPort = 79` is root-gated | Architect, Product | IN SCOPE | §4 — a binder **seam**: `previewOriginPlan` takes the bind attempt as a function, so the fallback arm is tested with a fake that fails 8444 and binds 51837; the real socket path keeps the `192.0.2.1` case for the pinned failure only |
| 2 | `preview_port = "8444"` demotes to `Nothing` silently — the frozen constraint forbids it | Architect, Product | CONSTRAINT CORRECTION → **operator decided** | **Refuse it.** `decodeSecurityConfig` (`Security.hs:509-528`) gains a presence check in the shape of `untrusted_execution` (`:518-528`): if `[gateway] preview_port` is in `tomlKeyPaths` and `pgcPreviewPort` is `Nothing`, `Left` naming the key and the raw value. Requirements amended (bullet + Done-when 9) |
| 3 | Citation: `Serve.hs:1089` is wrong; `runGateway` is at `:1077` | Architect | IN SCOPE | §4 corrected |
| 4 | `PreviewBindError` has no constructor for the "OS kept choosing the gateway port" give-up arm | Security | IN SCOPE | §4 — `PreviewAvoided Int` added, `Left` branch of `runPreviewOrigin` handles all three |
| 5 | `PreviewBindFailed IOException` still carries the exception the doc forbids showing | Security | IN SCOPE | §4 — replaced by a closed `BindFailClass` (no `IOException` in the type) |
| 6 | The avoid-check / retry could live in either function; a `bindPreviewSocket` that returned `pbPort == avoid` would pass the plan's tests | Security | IN SCOPE | §4 — `bindPreviewSocket` is **total on the invariant** (`pbPort /= avoid` or `Left`), plus a direct test of it |
| 7 | The pinned path must not be "hardened" into the retry (which would turn a refusal into a silent fallback) | Security | IN SCOPE | §4 — one clause: the avoid/retry applies only to the `0` entry of a **default** plan |
| 8 | The non-"in use" fix sentence is always "a port above 1024" — wrong for `address not available` | Designer, Product | IN SCOPE | §4 — per-class fix phrase table; §6 asserts the phrase for the class it exercises |
| 9 | "Set preview_port … to pin **it**" — nearest noun is the taken 8444 | Designer | IN SCOPE | §4 — "to pin the port" |
| 10 | `Serve.hs:1071-1074`'s `catch` still prints raw `show e` with the same prefix | Designer | IN SCOPE | §5 — named as the one remaining `show e`, with its reason (an unexpected exception has no better words) |
| 11 | Failure lines do not say the consequence (*Open in new tab* absent) | Designer | IN SCOPE | §4 — clause added to both failure lines |
| 12 | §3 message 2 says "port" unqualified | Designer | IN SCOPE | §3 — `[gateway] port` |
| 13 | §8 WU-1 claims *every* `SitePreviewOriginSpec` case; the mint/health cases are WU-2's | Product | IN SCOPE | §8 — ownership split stated |
| 14 | `test/Main.hs` citations `:453,620-622` are Signal/Telegram/Channels ConfigSpec, not the five | CTO | IN SCOPE | §6 — corrected to `:363,375,387,456,506,631` |
| 15 | A `getAddrInfo` failure may surface before `bind`, so the fixed phrase for the `192.0.2.1` class may be the "other" class | CTO | IN SCOPE | §4 — the class is chosen from the error type, not asserted per host |

### Round 4 (rev 6 → rev 7)

All five returned **CHANGES REQUIRED** again; every item is a local fix. The
legacy-config half of the amendment was closed by an operator decision.

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | Legacy `config.toml` `[gateway] preview_port = "8444"` is never refused: the migration only warns (`warnUndecodableGateway`, `Migrate.hs:302-308`) and moves nothing; `[gateway]` is not read at boot | Product | CONSTRAINT CORRECTION → **operator decided** | **`seal serve` refuses to boot.** §3 item 3 widened to the legacy table: after `migrateSecurityConfig` (`Serve.hs:235`), a `[gateway] preview_port` in `config.toml` that will not decode is a boot refusal naming the key and value; `MigrateSpec` case added |
| 2 | DW9 names a fractional value `preview_port = 8444.5`; no test specimen | Product | IN SCOPE | §6 — a float specimen added (`Toml.dioptional` demotes it too) |
| 3 | `BindFailClass` has no "in use" constructor, so `PreviewPortInUse` is unreachable through the `BindAttempt` seam | Architect | IN SCOPE | §4 — `BindAlreadyInUse` added to `BindFailClass`, chosen from `isAlreadyInUseError` inside `bindAttempt`; phrase row added |
| 4 | §3 item 3's predicate names only `gateway.preview_port`, but §6 requires bare `preview_port = "8444"` to be `Left` — the test passes with or without the check | Architect, CTO | IN SCOPE | §3 item 3 — the walk matches **either** the bare top-level `preview_port` or `[gateway] preview_port`; stated that the refusal fires with `scGateway = Nothing` too |
| 5 | `previewOriginPlan` rule 1 says "for each entry `p > 0`", which skips the `0` entry (the 65535 plan `[0]`) | Architect | IN SCOPE | §4 — the walk covers every entry; `p > 0` is only the guard on the `p == avoid` comparison |
| 6 | Pinned `Right` with `p == avoid` (reachable only if the boot refusal is bypassed) has three contradictory outcomes across rules 1, 3, 4 | Security | IN SCOPE | §4 — an explicit arm: close the socket and answer `Left (PreviewBindFailed BindOtherFailure p)`; the default/pinned distinction is the plan shape (one entry = pinned), stated as a clause |
| 7 | §3 item 3 has no 65535 variant; a non-text/non-int `AnyValue` (array, table, date) is unaddressed | Security | IN SCOPE | §3 — 65535 fix line added; a non-scalar value is quoted via a fixed `show`-free wording ("not a number") |
| 8 | §4's pinned-other log row hard-codes `port 8444` | Security | IN SCOPE | §4 — specimen marked `gcPreviewPort = Just 8444`, keyed on `p` |
| 9 | §3 item 3's message quotes `"8444"` then recommends `8444`; range wording differs from items 1-2; `Fix the value` names no act | Designer | IN SCOPE | §3 — `Set [gateway] preview_port to a port between 1 and 65535, or remove the line to use port + 1 (8444).`; range wording unified |
| 10 | `BindOtherFailure`'s phrase makes the outcome row a tautology (`could not be bound (the port could not be bound)`) | Designer | IN SCOPE | §4 — phrase column: no parenthetical for that class |
| 11 | `BindAddressNotAvailable`'s fix is ungrammatical ("Check host — …, or remove preview_port" dangles) | Designer | IN SCOPE | §4 — two plain sentences |
| 12 | §6 says `fixtures.ts:37` will stride `* 2`, but the file currently strides 1 and §6 calls the change a comment fix | CTO | IN SCOPE | §6 — the stride change is the change (`* 2`), the two comments go with it |
| 13 | `testSealLogger` is not a capture logger; `mkCaptureScribe`/`withCaptureLogger` are module-local (`ShutdownSpec.hs:45-68`) and must be copied or hoisted | CTO | IN SCOPE | §6 — says "capture-scribe helper copied from `ShutdownSpec.hs:45-68`" |

## 1. The problem

`runPreviewOrigin` binds port `0` (`SitePreviewOrigin.hs:132-140`, `bindPreviewSocket`), so the OS picks an ephemeral port that changes every restart. Measured 2027-01-01: palermo's ufw allows 22, 8443, 9000, 8123, 4222 and drops everything else, so `https://palermo.lab.mb.lan:35577/s/<tok>/B-scrub.html` times out although the listener answers 200 on palermo itself.

## 2. Config: `[gateway] preview_port`

| Layer | Change |
|---|---|
| `GatewayConfig` (`Gateway/Config.hs:45`) | `gcPreviewPort :: Maybe Int` — `Nothing` = unset (the default rule) |
| `defaultGatewayConfig` (`:74`) | `gcPreviewPort = Nothing` |
| `PartialGatewayConfig` (`:206`) | `pgcPreviewPort :: Maybe Int` |
| `gatewayConfigCodec` (`:161`) | `Toml.dioptional (Toml.integer "preview_port")`, same `fromIntegral` dimap as `port` |
| `withGatewayDefaults` (`:226`) | `gcPreviewPort = pgcPreviewPort p` — **not** resolved to a number |
| `Config/Migrate.hs` `gatewayKeys` (`:127`) | add `"preview_port"` |

The `Maybe` is load-bearing: the fallback rule applies to the **default** only, and `withGatewayDefaults` cannot say "this was defaulted" once it has filled an `Int`.

**Pre-existing, not fixed here (issues to file with this PR).** `gatewayKeys` omits four keys the codec reads — `file_explorer_enabled`, `file_download_prompt_bytes`, `file_download_chunk_bytes`, `file_download_allow_blocked` — so a legacy `config.toml` entry for one of them is dropped by the migration. An install whose `config.toml` still carries `[gateway]` has that table migrated into `security.toml`; identical for `host`, `port` and now `preview_port`.

## 3. Validation: one pure function

```haskell
-- Gateway/Config.hs, beside tlsConfigError; exported (§5)
previewPortConfigError :: GatewayConfig -> Maybe Text
```

`Just` when:

1. `gcPreviewPort cfg` is `Just p` and `p < 1 || p > 65535` →
   ```
   [gateway] preview_port must be a port between 1 and 65535, got 0.
     Set [gateway] preview_port to a port between 1 and 65535, or remove the line to use port + 1 (8444).
   ```
   The value is **interpolated** (`T.pack (show p)`), and the second line is the fix — every other `[gateway]` refusal carries one (`gatewayHostError` `:107`, `tlsOriginError` `:297`). At gateway port 65535 the fix line reads "… or remove the key to let the OS choose a port."
2. `gcPreviewPort cfg` is `Just p` and `p == gcPort cfg` →
   ```
   [gateway] preview_port is the same as [gateway] port (8443).
     Set [gateway] preview_port to a port between 1 and 65535 (not 8443), or remove the line to use port + 1 (8444).
   ```
   At 65535 the second line reads "… or remove the line to let the OS choose a port".
   All three refusals in this section share one shape: line 1 names the key and
   the offending value, line 2 is an imperative fix that starts with *Set* or
   *remove* (§0 r5 Designer-1).

3. **A `preview_port` that is present but not an integer** is a refusal, not a
   default. `Toml.dioptional` demotes both a type mismatch (`"8444"`), a float
   (`8444.5`) and a `Toml.validate` failure to `Nothing` — **measured**
   2027-01-01: all decode to `Success Nothing` — so this cannot be a codec-level
   check. It goes in `decodeSecurityConfig` (`Security.hs:509-528`), in the shape
   of the `untrusted_execution` presence check right there: walk
   `tomlKeyPaths toml` (which sees dotted spellings too, `:251-265`) and match
   **either** the bare top-level path `["preview_port"]` **or**
   `["gateway", "preview_port"]` (the bare spelling is what tomland yields for a
   top-level key — `scGateway` is `Nothing` then, and the refusal fires all the
   same; §0 r4 #4). When the path is present while `scGateway`'s `pgcPreviewPort`
   is `Nothing`, return the refusal — the check is one pure helper
   (`previewPortPresenceRefusal :: Toml.TOML -> Maybe Text`) which reads the
   effective gateway port for its fix line from the **same document** (`pgcPort`
   of its `[gateway]` table, else `8080`), so a bare top-level key is refused
   without needing `scGateway`. A **parsable** bare `preview_port = 8444` is
   `Right` with `scGateway = Nothing` — a stray top-level key is not gateway
   config (plan rev 5, §0 Feas r2 #1-2):
   ```
   [gateway] preview_port must be a port between 1 and 65535, got "8444".
     Set [gateway] preview_port to a port between 1 and 65535, or remove the line to use port + 1 (8444).
   ```
   The raw value is quoted from the parsed `AnyValue` with `Toml.matchText` /
   `Toml.matchInteger` / `Toml.matchDouble`: text is quoted (`"8444"`), an integer as
   `8444`, a **float** as its literal (`8444.5` — measured 2027-01-01: a float
   also decodes to `Success Nothing`, so the presence check is what catches it);
   a non-scalar value (array, table, date) renders as the fixed words `not a
   number` — never `show` of the `AnyValue` (§0 r4 #7, §0 r5 Designer-1). At gateway
   port 65535 the fix line reads "… or remove the line to let the OS choose a
   port". This makes `preview_port` the strictest key in `[gateway]`; `port` and
   the rest still demote silently — stated so nobody assumes a general change.

   **The legacy spelling too (§0 r4 #1, operator's decision).** A
   `[gateway]` table still sitting in `config.toml` is migrated on the next
   `seal serve` (`Serve.hs:235`). After `migrateSecurityConfig` runs, `Serve.hs`
   reads `config.toml`'s raw text (if it still carries `[gateway]`) and runs the
   same presence check over its `tomlKeyPaths`: a `preview_port` there that will
   not decode is the same boot refusal, naming the key and the value and the file
   it is in —
   ```
   [gateway] preview_port must be a port between 1 and 65535, got "8444".
     The value is in config.toml. Set [gateway] preview_port there to a port between 1 and 65535, or remove the line to use port + 1 (8444), then restart.
   ```
   This mirrors the existing `legacyConfigProblem` refusal in `AccessControl.hs:507-521`
   ("config.toml still carries pre-split security fields … run `seal serve` once").
   The migration itself is unchanged (it still warns and moves nothing,
   `Migrate.hs:302-308`).

`preview_port = 0` is refused — `0` is what **unset** already means.

Called from `Serve.hs` beside the `tlsConfigError` check (`:293`): `logIO logger ErrorS ("gateway: " <> ls err)` then `ioError (userError …)`, the shape the TLS and host refusals use, before anything binds.

### 3.1 What configure does (and does not) do

`planConfigure` and `printHints` are **unchanged**. `seal access-control configure --port N` does not refuse a pair that ends up equal and prints no warning: the requirements describe that path only as "`configure --port …` neither drops `preview_port` nor fills it in", and a new refusal or a new stderr line is new user-facing behaviour (§0 r2 #8, #10). The equal pair is caught at the next `seal serve` boot by §3, which is what the requirements specify.

`applyGatewayDeltas` (`AccessControl.hs:755`) is a record update, so `pgcPreviewPort` is preserved by construction; `emptyGateway` (`:813`) gets `pgcPreviewPort = Nothing`.

**Decided (§0 r2 #9, §0 r3 #2).** The operator chose option (b): an unparsable
`preview_port` is a boot refusal (§3 item 3). The requirements carry it as a
Behaviour bullet and Done-when 9. It is a read-time refusal in
`decodeSecurityConfig`, so the legacy `config.toml` migration path inherits it:
a `[gateway]` table with a quoted `preview_port` is refused by
`gatewayTableSurvives`'s decode before anything is moved (`Migrate.hs:156-168`).

## 4. Binding: a plan, a typed outcome, one log line

```haskell
-- Gateway/SitePreviewOrigin.hs; new import: Seal.Logging.Logger (SealLogger, logIO)

-- | The ports the preview listener may bind, in order.
--   Set:   [p]           — pinned, no fallback
--   Unset: [port+1, 0]   — default, then the OS
--          [0]  when port = 65535 (there is no port + 1)
previewPortPlan :: GatewayConfig -> [Int]

-- | A closed classification of a bind failure. Deliberately NOT the IOException:
--   nothing in a message may be the exception's `show` (§0 r2 #12).
data BindFailClass
  = BindAlreadyInUse            -- ^ the port was taken (isAlreadyInUseError)
  | BindPermissionDenied        -- ^ isPermissionError
  | BindAddressNotAvailable     -- ^ unsupported operation (no such IOErrorType as NoAddress: measured 2027-01-01)
  | BindOtherFailure            -- ^ anything else
  deriving stock (Eq, Show)

-- | Why a bind did not happen.
data PreviewBindError
  = PreviewPortInUse Int               -- ^ the pinned port (or port + 1) was taken
  | PreviewBindFailed BindFailClass Int -- ^ another error, and the port it was on
  | PreviewAvoided Int                -- ^ the OS kept choosing the gateway's port
  deriving stock (Eq, Show)

-- | A bound listener and the port it actually took.
data PreviewBind = PreviewBind
  { pbSocket :: Socket
  , pbPort   :: Int
  }

-- | One bind attempt: Right socket, or a Left with the error class.
type BindAttempt = Int -> IO (Either BindFailClass Socket)

-- | The real one: getAddrInfo (the host, the port) / openSocket / ReuseAddr 1 /
--   bind / listen 8, the sequence bindPreviewSocket uses today, closed on failure.
bindAttempt :: String -> BindAttempt

-- | The whole plan, as a pure decision over an injected attempt — so every arm,
--   including the OS fallback, is tested deterministically without a real port
--   clash (§0 r3 #1). @avoid@ is the gateway's port.
previewOriginPlan
  :: BindAttempt -> [Int] -> Int
  -> IO (Either PreviewBindError PreviewBind)

-- | bindAttempt for the configured host, then previewOriginPlan.
bindPreviewSocket :: String -> GatewayConfig -> IO (Either PreviewBindError PreviewBind)
bindPreviewSocket host cfg =
  previewOriginPlan (bindAttempt host) (previewPortPlan cfg) (gcPort cfg)
```

`previewOriginPlan` — the rules, all in one function. **The plan shape is the
distinction**: a one-entry plan is *pinned*, a plan containing the `0` entry is
*defaulted* (§0 r4 #6):

1. Walk **every** entry of the plan, `p >= 0` (`p > 0` is only the guard on the
   `p == avoid` comparison — §0 r4 #5; the `[0]` plan of the 65535 case must
   still be attempted). For each entry call the attempt with `p`.
   - `Right sock`, `p > 0 && p == avoid` → **close the socket** and answer
     `Left (PreviewBindFailed BindOtherFailure p)`. Reachable only if the §3
     boot refusal were bypassed (a pinned `preview_port == port` is refused at
     boot; a pinned plan has no `0` entry to retry) — §0 r4 #6. Never returns a
     socket on the gateway's port.
   - `Right sock` (otherwise) → `Right (PreviewBind sock p)`.
   - `Left cls` where the plan is **pinned** → `Left (PreviewPortInUse p)` when
     `cls == BindAlreadyInUse`, else `Left (PreviewBindFailed cls p)`. **No
     retry, no fallback** (the Constraints bullet).
   - `Left cls` where the plan is **defaulted** → if the next entry exists,
     remember `(cls, p)` and continue (§0 r2 #2: the requirement says the
     default falls back whenever it cannot be bound); at the end of the plan,
     `Left (PreviewPortInUse p)` or `Left (PreviewBindFailed cls p)` for the
     last failure.
2. The `0` entry asks the OS; `p == 0` never equals `avoid`, so step 1's
   `p == avoid` arm is the only guard needed — and if the OS hands out `avoid`
   anyway, close and re-enter the walk at the `0` entry, at most 3 times, then
   `Left (PreviewAvoided avoid)`.
3. **`bindPreviewSocket` is total on the invariant**: it answers `Right pb`
   with `pbPort pb /= avoid`, or `Left` (§0 r3 #6). A direct test asserts that,
   not only the base URL.
4. **The retry applies only to the `0` entry of a defaulted plan** (§0 r3 #7,
   §0 r5 #1). The `p == avoid` *check* itself is unconditional — it is rule 1's
   first arm and applies to every plan, so no entry can ever answer `Right` on
   the gateway's port. Only the *retry* is confined to a defaulted plan: a
   pinned port never retries; it is refused, never silently replaced.

`BindAlreadyInUse` is chosen inside `bindAttempt` from `isAlreadyInUseError`
(measured on macOS 2027-01-01: a taken port gives `ioeGetErrorType = resource
busy` and `isAlreadyInUseError == True`); `BindPermissionDenied` from
`isPermissionError` (`127.0.0.1:80` → `permission denied`);
`BindAddressNotAvailable` from `UnsupportedOperation` (a non-local host
`192.0.2.1` → `unsupported operation`; `IOErrorType` has no `NoAddress`
constructor — measured 2027-01-01); else `BindOtherFailure`. A `getAddrInfo`
failure lands in the same classification.

`runPreviewOrigin` takes a logger — `runPreviewOrigin :: SealLogger -> GatewayConfig
-> ApiDeps -> PreviewOriginHandle -> IO ()` (precedent: `gatewayApp :: SealLogger ->
…` `Server.hs:69`, `runGateway :: SealLogger -> …` `Server.hs:316-323`; two call
sites: `Serve.hs:1071` and `SitePreviewOriginSpec.hs:472`):

```haskell
runPreviewOrigin logger cfg deps h =
  bindPreviewSocket (T.unpack (gcHost cfg)) cfg >>= \case
    Left err -> logIO logger WarningS (bindFailureLine cfg err)  -- return; no throw
    Right pb -> do
      setPreviewOriginBase h (previewOriginAt cfg (gcHost cfg) (pbPort pb))
      forM_ (bindOutcomeLine cfg pb) (logIO logger InfoS)  -- or WarningS per row
      serve pb
  where serve pb = ...   -- the unchanged TLS / runSettingsSocket branch
```

Every message is **one line** (§0 r1 #20), names the condition **in words** — no
`show` of an `IOException` anywhere (§0 r2 #12) — and every failure line has the
same shape: what failed, the consequence, the key and the fix (§0 r2 #13, §0 r3 #11).

| Outcome | What happens | Log |
|---|---|---|
| pinned, bound | serves | `InfoS`: `site preview origin: listening on <bound>.` |
| pinned, in use | logs and **returns**. `previewOriginBaseUrl` stays `Nothing` → mint 503 (`API.hs:4799-4803`) → *Open in new tab* absent (A6 §4, `siteTab.ts:57`); the preview origin is off. In-pane preview unaffected. | `WarningS`: `site preview origin did not start: port 8444 is already in use, so Open in new tab is unavailable. Set [gateway] preview_port in ~/.seal/security.toml to a free port, or remove it.` |
| pinned, other bind error | as above | `WarningS`: `site preview origin did not start: port <p> could not be bound<phrase>, so Open in new tab is unavailable. <class fix>` |
| default, `port+1` bound | serves | `InfoS`: `site preview origin: listening on <bound>.` |
| default, `port+1` taken → OS port | serves | `WarningS`: `site preview origin: port 8444 is already in use; listening on <bound> instead. Set [gateway] preview_port in ~/.seal/security.toml to pin the port.` (one record, §0 r1 #20; §0 r3 #9) |
| default, `port+1` fails otherwise → OS port | serves (§0 r2 #2) | `WarningS`: `site preview origin: port <p> could not be bound<phrase>; listening on <bound> instead. Set [gateway] preview_port in ~/.seal/security.toml to pin the port.` |
| default, `port = 65535` → OS port | serves | `WarningS`: `site preview origin: the gateway port is 65535, so there is no port + 1; listening on <bound>. Set [gateway] preview_port in ~/.seal/security.toml to pin the port.` |
| default, the OS handed out the gateway port 3 times | returns | `WarningS`: `site preview origin did not start: the OS kept choosing the gateway port (8443), so Open in new tab is unavailable. Set [gateway] preview_port in ~/.seal/security.toml to pin the port.` |

**Class → phrase and fix (§0 r3 #8, §0 r4 #10, #11):**

| `BindFailClass` | phrase | fix |
|---|---|---|
| `BindAlreadyInUse` | `already in use` (not parenthesised — the outcome row says it) | `Set [gateway] preview_port to a free port, or remove it.` |
| `BindPermissionDenied` | `permission denied` | `Set [gateway] preview_port to a port above 1024, or remove it.` |
| `BindAddressNotAvailable` | `address not available` | `Check [gateway] host: this port cannot be bound on that address. Or remove [gateway] preview_port.` |
| `BindOtherFailure` | **empty `Nothing`** — no parenthetical at all, and no stray comma (§0 r4 #10, §0 r5 Designer-2) | `Check [gateway] host and [gateway] preview_port in ~/.seal/security.toml, or remove preview_port.` |

The phrase column is `Maybe Text`, and **`<phrase>` in the rows above is the
whole slot, separator included**:

```haskell
phraseSlot :: Maybe Text -> Text   -- ""            for BindOtherFailure (Nothing)
phraseSlot = maybe "" (\ph -> " (" <> ph <> ")")  -- " (permission denied)", …
```

so one template per row covers every class with no stray comma or double space:
`could not be bound (permission denied), so Open in new tab is unavailable.`
and `could not be bound, so Open in new tab is unavailable.` (§0 r5 Designer-2).

Every row above shows the pinned specimen, so `8444` stands for `p` — the pinned
`preview_port`, or `gcPort + 1` when it is unset — never a literal (§0 r4 #8);
item 2's `(not 8443)` and item 1's `(8444)` are likewise the interpolated
gateway port and `gcPort + 1`.

`setPreviewOriginBase h (previewOriginAt cfg host pbPort)` uses the port actually bound, so `/api/health`'s `previewOrigin`, the mint's `url`/`origin` (`API.hs:4807-4811`) and the frontend link name the real port with no change. `gcHost` remains the bind address — no separate host key. TLS is unchanged: same socket, same `gcTlsCert`/`gcTlsKey` branch, same certificate.

The preview fork (`Serve.hs:1069-1074`) runs **before** `runGateway` (`Serve.hs:1077`), which is why the avoid-invariant matters (§0 r2 #1; citation corrected, §0 r3 #3).

## 5. What is not touched, and the export lists

- The frontend: no change (`siteTab.ts` uses whatever `url` the mint answered).
- `PreviewToken.hs`, the token store, the CSP, the route table: unchanged.
- `API.hs`'s mint and `/api/health`: unchanged.
- `seal access-control configure`, `printHints`, `printConfigure`, `status`: unchanged (§3.1).
- **Export lists (§0 r1 #16):** `Seal.Gateway.Config` (`Config.hs:12-27`) adds `previewPortConfigError`; `Seal.Gateway.SitePreviewOrigin` (`SitePreviewOrigin.hs:30-41`) adds `previewPortPlan`, `BindFailClass (..)`, `PreviewBindError (..)`, `PreviewBind (..)`, `BindAttempt`, `bindAttempt`, `previewOriginPlan`, `bindPreviewSocket`. `Gateway/Config.hs`'s module header comment gains the key's one line; `SitePreviewOrigin.hs`'s header comment (which says the port is ephemeral, `:106-110`) is rewritten.
- **One `show e` remains, by design (§0 r3 #10):** `Serve.hs:1073` still logs `site preview origin did not start: ` <> `show e` for an `SomeException` that `runPreviewOrigin` did not classify. It is the last-resort arm for an error the typed path could not name — there is no better wording for an exception whose class is unknown — and it is reachable only if `runPreviewOrigin` itself fails outside the bind (e.g. `runSettingsSocket`).
- The boot refusal (§3) is the **only** gate on an equal pair; the migration path can move an equal pair into `security.toml` and the next `seal serve` refuses (§0 r2 #14).
- **Pre-existing (issues to file with this PR):** `socketPort` (`SitePreviewOrigin.hs:143-146`) matches only `SockAddrInet`, so an IPv6 `host` (`::1`, `::`) fails the bind with a pattern-match error; and the four `gatewayKeys` omissions (§2).

## 6. Test plan

**`test/Seal/Gateway/ConfigSpec.hs`** (pure):

- `previewPortConfigError defaultGatewayConfig == Nothing`.
- `Just 8444` with `gcPort = 8443` → `Nothing`; `Just 8443` with `gcPort = 8443` → `Just` naming both `preview_port` and `8443`; `Just 0` and `Just 65536` → `Just` **containing the offending value** (`"0"`, `"65536"`), naming `1`, `65535` and the fix line; `Just 65535` with `gcPort = 65535` → the second line says the OS chooses.
- codec: `preview_port = 9444` decodes to `gcPreviewPort = Just 9444`; absent decodes to `Nothing` (**assert `Nothing`**, not a number — pins §2's `Maybe`).
- **unparsable `preview_port` is refused (§3 item 3, Done-when 9)** — in `test/Seal/Config/SecuritySpec.hs` beside the `untrusted_execution` presence tests: `decodeSecurityConfig "preview_port = \"8444\"\n"` (bare, `scGateway = Nothing`) → `Left` containing `preview_port` and `8444`; `decodeSecurityConfig "[gateway]\npreview_port = \"8444\"\n"` → `Left`; dotted `gateway.preview_port = "8444"` → `Left`; **fractional** `[gateway]\npreview_port = 8444.5` → `Left` (§0 r4 #2); a non-scalar `[gateway]\npreview_port = [1, 2]` → `Left` with the `not a number` wording; `preview_port = 8444` → `Right` with `Just 8444`; absent → `Right` with `Nothing`. **Mutation check:** removing the presence check must fail every `Left` case above.
- **the legacy `config.toml` `[gateway]` table is refused too (§3 item 3, §0 r4 #1)** — in `test/Seal/Config/MigrateSpec.hs` (or a `ServeWiringSpec`-style assertion if the refusal lives in `Serve.hs`): a `config.toml` with `[gateway]\npreview_port = "8444"` and no `security.toml` → the boot path that follows `migrateSecurityConfig` answers the refusal naming `preview_port` and `8444`; `preview_port = 8444` → proceeds as today.

**`test/Seal/Gateway/SitePreviewOriginSpec.hs`** (real sockets; capture-scribe helper **copied** from `ShutdownSpec.hs:45-68` — `mkCaptureScribe`/`withCaptureLogger` are module-local and not exported, §0 r4 #13):

- `previewPortPlan`: set → `[p]`; unset with 8443 → `[8444, 0]`; unset with 65535 → `[0]`.
- pinned port honoured: `gcPreviewPort = Just p` (from `RawHttpServer.freePort`) → `previewOriginBaseUrl` ends `:p`, and it answers HTTP.
- pinned port taken: hold a listener on `p`; `runPreviewOrigin` **returns without setting a base URL**, and the captured log contains the port number, `preview_port` and `already in use`. **Mutation check:** removing the catch-and-log must fail this.
- pinned port that cannot bind otherwise: a **deterministic** non-`EADDRINUSE` failure, not a privileged port (§0 r2 #17) — `gcHost` set to a non-local address (`192.0.2.1`; measured 2027-01-01: `ioeGetErrorType = unsupported operation`, `isAlreadyInUseError == False`, and it may arrive from `getAddrInfo` rather than `bind`, §0 r3 #15 — the class is chosen from the error type, so either lands in `BindOtherFailure`/`BindAddressNotAvailable`). The log says it could not be bound, names `preview_port`, does **not** say "already in use", and does **not** contain `Exception`/`IOException`/`user error` (the class phrase table is asserted for the class the machine yields). A privileged-port specimen (`Just 1`) is optional and gated on `getEffectiveUserID /= 0`.
- default taken → fallback: hold a listener on `q`, `gcPort = q - 1`, `gcPreviewPort = Nothing` → binds an OS port ≠ `q` and ≠ `q - 1`, base URL names it, log has the "already in use … listening on <bound> instead" sentence. **Mutation check:** removing the fallback arm must fail this.
- default free: `gcPort = q - 1` with `q` free → bound port is exactly `q`.
- default falls back on a non-"in use" failure too: covered by the fake-attempt case above (§0 r3 #1); the real-socket specimen is the **pinned** one (below), where a non-local `gcHost` fails the single attempt.
- `port = 65535` → binds an OS port, no "already in use" text anywhere in the log (§0 r1 #1).
- **the gateway port is never taken by the shadow (§0 r2 #1, §0 r3 #6):** a direct `bindPreviewSocket` case asserts `pbPort pb /= gcPort cfg`, and — with a fake `BindAttempt` that hands out `gcPort` once then a free port — `previewOriginPlan` retries and answers the free port; with a fake that always hands out `gcPort`, it answers `Left (PreviewAvoided gcPort)` after 3 attempts. Separate fake-attempt cases: a **default** plan where the first entry fails with `BindPermissionDenied` falls through to the `0` entry and serves (§0 r3 #1 — the real-socket version of that arm is unbuildable, hence the seam); a **pinned** plan where the single entry fails with `BindPermissionDenied` answers `Left (PreviewBindFailed BindPermissionDenied p)` and never retries.
- **the mint and the health payload carry the bound port (Done-when #1/#2, §0 r2 #6):** through `apiApp` (or the mint handler directly), a mint over a preview origin bound on a chosen port answers `url` and `origin` containing `:<port>`; the `/api/health` body contains `"previewOrigin":"http://127.0.0.1:<port>"`.
- `withPreviewOrigin` gains a logger and a `GatewayConfig` (§0 r1 #18).

**`test/Seal/Command/ServeWiringSpec.hs`** (§0 r2 #7): a call-site assertion that `Serve.hs` calls `previewPortConfigError` before the preview fork — same shape as the existing scoped source assertions (`ServeWiringSpec.hs:1-30`).

**Arity sites that break to compile** (module-qualified, §0 r2 #18): `src/Seal/Command/AccessControl.hs:814` (`emptyGateway`), `test/Seal/Gateway/ConfigSpec.hs:73,81,91`, `test/Seal/Config/TemplatesSpec.hs:383`, `test/Seal/Config/SecuritySpec.hs:450`, `test/Seal/Command/AccessControlSpec.hs:179,193,385`, and the two **positional** constructors at `test/Seal/Command/AccessControlSpec.hs:262` and `:289` (§0 r1 #4). Confirmed complete by the Architect (no `GatewayConfig` positional literal exists). `test/Main.hs` needs no edit — the five specs are already registered (`:363` Gateway.ConfigSpec, `:375` Command.AccessControlSpec, `:387` Gateway.SitePreviewOriginSpec, `:456` Config.TemplatesSpec, `:631` Command.ServeWiringSpec; §0 r2 #20, §0 r3 #14).

**`test/Seal/Config/TemplatesSpec.hs`**: `sampleSecurityConfig` gets `pgcPreviewPort = Just 8444`; the existing "security.toml mentions every leaf key" guard fails until `config/templates/security.toml` documents it — the guard is the test.

**`test/Seal/Command/AccessControlSpec.hs`**: `configure --port 9000` on a `security.toml` carrying `preview_port = 9444` keeps `9444`; on one without it writes none.

**E2E:** today `frontend/e2e/fixtures.ts:37` is `port: BASE_PORT + 1 + workerInfo.parallelIndex` — stride **1** — so worker 0's default preview port (`gateway+1`) is worker 1's gateway port and e2e collides (§0 r4 #12). **WU-4 changes the stride to `* 2`** (`BASE_PORT + 1 + workerInfo.parallelIndex * 2`), so worker *i*'s default preview port (`+1`) is free and the **default** path is what e2e exercises. `gateway.ts` / `lifecycleGateway.ts` keep writing only `port` — no `preview_port`, no `freePort()` race (§0 r1 #8). The two stale comments go with the stride (§0 r2 #19): `frontend/e2e/fixtures.ts:8-9` and `frontend/playwright.config.ts:7` both say "SEAL_E2E_PORT + 1 + its slot". No spec file changes.

**Docs:**

- `config/templates/security.toml`: a commented `# preview_port = 8444` under `[gateway]` with the port+1 default, the OS fallback, and the firewall sentence.
- `docs/web-access-control.md`, after the `[gateway]` block (`:91-102`): the site preview listens on a second port — the gateway's `port` + 1, or `preview_port` when set — open it on the firewall for *Open in new tab*; when the default is taken the log names the OS-chosen port and `preview_port` pins it; `preview_port = port` is a boot refusal.

## 7. Risks and premises

- **A second port on the host.** A gateway on `8443` also binds `8444`. A port already used by something else: the default falls back (logged), a set `preview_port` fails to start (logged) — never hijacks it, never the gateway's own port (§4).
- **A predictable port is a reachable port.** The preview origin already binds `gcHost` with the token as its confinement and the origin boundary as its isolation (A3/A6). Pinning the port changes nothing about who can reach it (§0 r1 #11).
- **A reachable-but-blocked link stays silent.** Out of scope by the requirements (§0 r1 #21).
- **`preview_port = 0`** is refused; "let the OS choose" is spelled by removing the key.

## 8. Unit order (TDD, §0 r1 #19, §0 r2 #5)

A new field in `PartialGatewayConfig` does not compile until every literal and both
positional constructors are fixed; and the `runPreviewOrigin` signature change leaves
`Serve.hs:1071` and the test helper uncompilable until they are updated. So the
config surface and the bind plan land in **one** commit, and each later commit builds
on a green tree:

1. **WU-1 (one commit) — config surface + bind plan** (also `Serve.hs`'s legacy-`config.toml` `preview_port` refusal, beside `migrateSecurityConfig` at `:235`, and its `MigrateSpec` case, §0 r4 #1). `gcPreviewPort` / `pgcPreviewPort` (codec, default, `withGatewayDefaults`), `gatewayKeys`, the export-list rows, every arity site, `previewPortPlan`, `PreviewBindError`, `PreviewBind`, `bindPreviewSocket`, `runPreviewOrigin`'s logger parameter and its two call sites, `Serve.hs`'s `previewPortConfigError` refusal, and the `config/templates/security.toml` `# preview_port = 8444` line — the template line **must** be here, not later: `sampleSecurityConfig` becomes `Just 8444` and `TemplatesSpec`'s leaf-key guard (`TemplatesSpec.hs:135-137`) then requires the key to be in the template (§0 r2 #16). Tests written first: `ConfigSpec.hs`'s `previewPortConfigError`/codec cases, `SecuritySpec.hs`'s unparsable-`preview_port` refusal cases, and the **plan/bind** cases in `SitePreviewOriginSpec.hs` (plan, pinned honoured/taken/other, default taken→fallback, default free, 65535, avoid-invariant, fake-attempt arms) — each with its mutation check. The **mint/health** cases belong to WU-2 (§0 r3 #13). Compile-RED until the field and the signatures exist; then behaviour-RED until the logic is in.
2. **WU-2 — the mint/health assertion and the wiring assertion** (`§0 r2 #6, #7`; §0 r3 #13): `SitePreviewOriginSpec.hs`'s mint + health cases, `ServeWiringSpec.hs`'s call-site assertion (red against the pre-change `Serve.hs` fixture where the line is absent).
3. **WU-3 — `docs/web-access-control.md`** (the template is already in WU-1, §0 r2 #16).
4. **WU-4 — e2e fixture stride** (`frontend/e2e/fixtures.ts:37`).
5. **WU-5 — `make check`, then the manual run (Done-when #8)**: run `seal serve` on a real gateway with `preview_port` set, open *Open in new tab*, record the result in the PR's *How this was verified*. Also file the two pre-existing issues (§5).

Each unit ends with `make check` green.
