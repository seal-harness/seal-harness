# Implementation plan — a configurable port for the static site preview origin

<!-- requirements: docs/superpowers/requirements/2027-01-01-site-preview-port-requirements.md (frozen, amended 2027-01-01) -->
<!-- design: docs/superpowers/specs/2027-01-01-site-preview-port-design.md (rev 8, APPROVED — gate record 2027-01-01-site-preview-port-gate.md) -->
<!-- branch: feat/site-preview-port -->
<!-- drafted: 2027-01-01 (rev 1 — plan gate pending) -->

## Gate status

**Design review gate: APPROVED** 2027-01-01 on design rev 8 (5 reviewers, 5
rounds + confirmations — see the gate record).

**Plan review gate**: round 1 — all three FAIL (rev 2-3 apply). Round 2 — Scope
& Alignment PASS; Feasibility FAIL, Completeness FAIL (rev 4-5 apply). Round 3 —
Scope & Alignment PASS, Completeness PASS, Feasibility FAIL (rev 6 applies).
**Round 4 — Feasibility PASS, Completeness PASS, Scope & Alignment PASS.**
APPROVED; three one-line import warnings applied as rev 7 (below).

## Plan-gate triage (rev 1 → rev 2)

Round 1 — Feasibility was still running when rev 2 was written; its findings are
folded into rev 3.

| # | Finding | Reviewer | Bucket | Rev 2 change |
|---|---|---|---|---|
| 1 | **Done-when 6 has no plan item and no test**: `configure --port N` preserving `preview_port` is neither stated nor asserted (`AccessControlSpec.hs:235`'s `describe "configure"` has no such case) | Completeness, Scope | under-scoping | §3 WU-1 DoD 12 — the preservation is by `applyGatewayDeltas`'s record update (`AccessControl.hs:754-758`, stated), plus two `AccessControlSpec` cases: `configure --port 9000` on a `security.toml` carrying `preview_port = 9444` keeps `9444`; on one without it writes none |
| 2 | **Done-when 4's second half unverified**: no assertion that the mint answers 503 and *Open in new tab* is absent, and none that the in-pane preview is unaffected | Completeness | verification gap | §4 WU-2 DoD 1 — a `ApiFilesSiteSpec` case: with `adPreviewOrigin` on a handle whose base is still `Nothing` (the pinned-failure state), `POST /api/files/site-preview` answers 503 (already true, now pinned to this path); and the existing `ApiFilesSiteSpec` "serving a site" cases stay green (the in-pane path is the gateway origin — no new assertion needed, stated) |
| 3 | **Done-when 9's legacy half has no testable anchor**: the legacy check is inline in `Serve.hs`, so `MigrateSpec` has nothing to call and `ServeWiringSpec` covers only `previewPortConfigError` | Completeness | design gap | §3 WU-1 DoD 5 — the legacy check is an **exported** function: `legacyPreviewPortError :: Text -> Either Text ()` in `Seal.Config.Migrate` (pure, over `config.toml`'s text: parse, walk `tomlKeyPaths` for `gateway.preview_port` / bare, answer the refusal), called by `Serve.hs` after `migrateSecurityConfig`; `MigrateSpec` calls it directly; `ServeWiringSpec` asserts the call |
| 4 | **Codec decode cases dropped** (`preview_port = 9444` → `Just 9444`; absent → `Nothing`, "assert `Nothing`") | Scope | test gap | §3 WU-1 DoD 3 — both `ConfigSpec` codec cases added (`gatewayTableCodec`), asserting `Nothing` not a number |
| 5 | Negative value (`-1`) not named in any case list | Completeness | minor gap | §3 WU-1 DoD 3 adds `Just (-1)` → `Just` |
| 6 | Rollback / downgrade not addressed | Completeness | minor gap | §6 "Rollback" — a downgraded binary ignores `preview_port` (the codec has no such key, and `Toml` ignores unknown keys), so reverting is safe; stated |
| 7 | No regression assertion for "the in-pane preview is unchanged" / "no TLS change" | Completeness | minor gap | §4 WU-2 DoD 2 — the existing `ApiFilesSiteSpec` and `SitePreviewOriginSpec` cases are the regression gate (they are not modified); stated |
| 8 | "Same presence check" written twice (`Security.hs` and `Serve.hs`) | Scope | complexity | §3 WU-1 DoD 4-5 — **one** pure helper `previewPortPresenceRefusal :: Toml.TOML -> Maybe Text` in `Seal.Config.Security`, used by `decodeSecurityConfig` and by `legacyPreviewPortError` — the two-file logic is one function |
| 9 | The `ServeWiringSpec` order assertion cites `:1069`; the `runPreviewOrigin` call site is `:1071` | Completeness | citation | §4 WU-2 DoD 3 cites `:1071` |
| 10 | **Feasibility claimed `Toml.matchText`/`matchInteger`/`matchDouble` are fabricated** | Feasibility | **REBUTTED** | Measured 2027-01-01 in the flake dev shell (`ghc -e ':t Toml.matchInteger'`): `Toml.matchText :: Value t -> Either MatchError Text`, `Toml.matchInteger :: Value t -> Either MatchError Integer`, `Toml.matchDouble :: Value t -> Either MatchError Double` — all real, and `tomland` is the project's own dependency. Design §3's `Toml.matchInt` was the wrong spelling: both documents now say `Toml.matchInteger` |
| 11 | **Wrong import list**: `Seal.Logging.Logger` exports no `Severity` and no `ls`; `WarningS`/`InfoS`/`ErrorS` and `ls` are Katip names | Feasibility | IN SCOPE | §3 WU-1 DoD 7 — `SitePreviewOrigin.hs` imports `Katip (Severity (..), ls)` (precedent `Serve.hs:41`) as well as `Seal.Logging.Logger (SealLogger, logIO)` |
| 12 | The legacy `config.toml` float/array spellings unaddressed | Feasibility | IN SCOPE | §3 WU-1 DoD 5 — `legacyPreviewPortError` uses the shared `previewPortPresenceRefusal`, so it catches them; two `MigrateSpec` cases added |
| 13 | Export-list citation `Config.hs:12-26` is stale — the list is `:12-27` | Feasibility | IN SCOPE | §3 DoD 3 and design §5 corrected to `:12-27` |
| 14 | WU-1 is 13 files in one commit — achievable but every line must be right | Feasibility | WARNING (accepted) | Design §8 fixes the single commit; the plan's DoD list is the checklist |

## Plan-gate triage (round 2 → rev 4)

| # | Finding | Reviewer | Bucket | Rev 4 change |
|---|---|---|---|---|
| 1 | The legacy `config.toml` refusal runs *after* `migrateSecurityConfig`, yet the migration may consume the `[gateway]` table — and nothing states the table survives an unparsable `preview_port`, so the refusal could silently never fire | Completeness r2 | IN SCOPE | §3 WU-1 DoD 2 + DoD 5 — the chain stated: with `"preview_port"` in `gatewayKeys` (`Migrate.hs:127-131`), `gatewayTableSurvives` (`:156-168`) compares the raw leaf paths against the re-encoded table, and an unparsable value leaves the key out of `reEncoded`, so it returns `False` → `warnUndecodableGateway` warns and **moves/strips nothing** → `config.toml` keeps `[gateway]` → the post-migration check sees it. New `MigrateSpec` case: legacy bad value + migratable table → nothing moved, `config.toml` keeps the table, `legacyPreviewPortError` answers `Left` |
| 2 | Done-when #2's "the link names that port" is unverified **on the fallback path**: the fallback test asserts the bound port and the log, the mint/health tests use a chosen port | Completeness r2 | IN SCOPE | §3 WU-1 DoD 9 — the fallback case also asserts `previewOriginBaseUrl` ends in `:<bound>`; §4 WU-2 DoD 1 — the mint case is run **over the fallback origin** too (bind with `port+1` occupied → a mint answers `url` containing the OS-chosen port) |
| 3 | WU-2 DoD 4's source assertion is under-specified: `ServeWiringSpec.hs` has `lineOf`/`firstLineContaining` (`:117-129`) over `codeLines`, and a wrong needle passes vacuously | Completeness r2 | IN SCOPE | §4 WU-2 DoD 4 — names the helpers and the needles: `lineOf "previewPortConfigError" src` `<` `lineOf "runPreviewOrigin logger" src`; `lineOf "legacyPreviewPortError" src` `>` `lineOf "migrateSecurityConfig paths" src`; and a presence assertion (`shouldSatisfy isJust`) for each needle so a rename fails loudly rather than vacuously |

## Plan-gate triage (round 2 → rev 5, Feasibility)

| # | Finding | Reviewer | Bucket | Rev 5 change |
|---|---|---|---|---|
| 1 | **A bare top-level `preview_port = 8444` decodes with `scGateway = Nothing`** — no field can carry `Just 8444`, so DoD 4's "`preview_port = 8444` → `Right` with `Just 8444`" is unimplementable for the bare spelling | Feasibility r2 | IN SCOPE | §3 DoD 4 — the `Right` case is the **`[gateway]`** spelling (`[gateway]\npreview_port = 8444` → `scGateway`'s `pgcPreviewPort = Just 8444`); a bare `preview_port = 8444` → `Right` with `scGateway = Nothing` (a stray top-level key is not gateway config, so it is only ever *refused* when unparsable — the amended Behaviour bullet's "unparsable" clause) |
| 2 | **The refusal message needs the gateway `port`** ("port + 1 (8444)", the 65535 variant) but `previewPortPresenceRefusal :: Toml.TOML -> Maybe Text` carries none, and for the bare spelling `scGateway` is `Nothing` | Feasibility r2 | IN SCOPE | §3 DoD 4 — the helper reads the effective gateway port **from the same document** (`pgcPort` of its `[gateway]` table, `fromMaybe 8080` — `gcPort defaultGatewayConfig`), so both `decodeSecurityConfig` and `legacyPreviewPortError` print `port + 1` and the 65535 variant without a second parameter |
| 3 | Explicit import lists to edit: `Migrate.hs:57-61` (`Seal.Config.Security` name list) and `Serve.hs:121` (`Seal.Gateway.Config` name list) | Feasibility r2 | WARNING | §3 DoD 4, 5, 8 name both import-list edits as compile requirements |
| 4 | `Network.Socket` import list has no `close`; the existing `addr : _ <- getAddrInfo …` is partial; `pbPort` must come from `socketPort`, and `socketPort`'s fate under `-Werror` is unstated | Feasibility r2 | WARNING | §3 DoD 6 — add `close` to the `Network.Socket` import; `bindAttempt` handles the empty `getAddrInfo` list as `Left BindOtherFailure` (never a partial bind); `pbPort` is read from the bound socket with `socketPort` (kept, still used) |
| 5 | `BindAttempt` fakes must hand back real `Socket`s; `RawHttpServer` exports only `freePort` | Feasibility r2 | WARNING | §3 DoD 9 — the fakes build their own sockets with `Network.Socket` (`openSocket`/`bind`/`listen` on port `0` and `getSocketName`), or wrap `RawHttpServer.freePort`; `pbPort` is read from the socket, never from the plan entry |
| 6 | The pinned-other specimen does not state `gcPreviewPort = Just p`; and a defaulted plan whose `0` entry also fails gives `PreviewBindFailed cls 0`, which has no message row | Feasibility r2 | WARNING | §3 DoD 9 — the specimen states `gcPreviewPort = Just p`, `gcHost = 192.0.2.1`; the last-failure message for the `0` entry reads `an OS-chosen port` where `<p>` would be `0` (design §4 table row 4's wording, stated in the plan's DoD 9 assertion) |

## Plan-gate triage (round 3 → rev 6, Feasibility)

| # | Finding | Reviewer | Bucket | Rev 6 change |
|---|---|---|---|---|
| 1 | **`lineOf "legacyPreviewPortError" src > lineOf "migrateSecurityConfig paths" src` cannot go green**: `lineOf` scans import lines (`ServeWiringSpec.hs:112-128`), and the import lands at `Serve.hs:89`, before the call at `:235` | Feasibility r3 | IN SCOPE | §4 WU-2 DoD 4 — the needles are **call-site shaped** (the file's own precedent `mkOllamaProbes ` / `resolveContextThreshold cfg`, `:86-88`): `lineOf "legacyPreviewPortError " src` (with the trailing space, i.e. with an argument) must be `>` `lineOf "migrateSecurityConfig paths" src`, and `lineOf "previewPortConfigError gwCfgAccess" src` (argument included) `<` `lineOf "runPreviewOrigin logger" src`; the presence assertions use the same argument-bearing needles, so an import line cannot satisfy them |
| 2 | **`lineOf "previewPortConfigError" src < lineOf "runPreviewOrigin logger" src` passes with the boot check absent** — the import line at `Serve.hs:121` contains the bare name | Feasibility r3 | IN SCOPE | same as #1 — argument-bearing needles; a `shouldSatisfy isJust` on the needle fails if the call is renamed or removed |
| 3 | The `Seal.Config.Migrate` import list (`Serve.hs:89`) must gain `legacyPreviewPortError` — not named | Feasibility r3 | WARNING | §3 WU-1 DoD 5 names the `:89` edit |
| 4 | Three unstated import edits in `SitePreviewOrigin.hs`: `Control.Exception (try, IOException)`, `System.IO.Error (isAlreadyInUseError, isPermissionError, ioeGetErrorType, IOErrorType (..))` | Feasibility r3 | WARNING | §3 WU-1 DoD 6 names them (precedent `FileExplorer.hs:30,50`) |
| 5 | **`tomlKeyPaths` returns paths only, no values**; a root `tomlPairs` lookup misses `[gateway]`-header values; `Toml.match*` take `Value t`, not the stored existential `AnyValue` | Feasibility r3 | IN SCOPE (design) | §3 DoD 4 — the helper does not use `tomlKeyPaths`; it uses the **AST walk the codebase already has** (`Config/File.hs:340-373`, `contextSectionMalformed`'s `dotted`/`inTable`/`subTable` shape): read the three spellings' `AnyValue`s directly out of `Toml.tomlPairs`/`Toml.tomlTables` — a value-carrying walk — and classify each with a constructor match (`Toml.Integer _` ⇒ fine; `Toml.Text _`/`Toml.Double _`/anything else ⇒ refusal, quoting a `Text` or showing an `Integer`). No `Toml.match*` call is needed; the "fabricated API" question in r1 #10 is moot |
| 6 | `previewOriginAt cfg host pbPort` — `pbPort` is a `PreviewBind` field, not an `Int` | Feasibility r3 | WARNING | §3 DoD 7 writes `previewOriginAt cfg host (pbPort pb)` |
| 7 | `NoAddress` is not an `IOErrorType` constructor (measured 2027-01-01: the 19 constructors are `AlreadyExists`, `NoSuchThing`, `ResourceBusy`, `ResourceExhausted`, `EOF`, `IllegalOperation`, `PermissionDenied`, `UserError`, `UnsatisfiedConstraints`, `SystemError`, `ProtocolError`, `OtherError`, `InvalidArgument`, `InappropriateType`, `HardwareFault`, `UnsupportedOperation`, `TimeExpired`, `ResourceVanished`, `Interrupted`) | Feasibility r3 (measured here) | IN SCOPE (design) | Design §4 corrected: `BindAddressNotAvailable` ← `UnsupportedOperation` only; the class table keeps three classes. A `getAddrInfo` failure and a `bind` failure both classify from the same `IOException` |

## Plan-gate triage (round 4 → rev 7, warnings only)

Round 4: **all three PASS**. Three one-line import edits the Feasibility reviewer
named as warnings are folded in; no blocking finding.

| # | Warning | Reviewer | Rev 7 change |
|---|---|---|---|
| 1 | `Seal.Config.Security` needs `Data.List.NonEmpty` (for `NonEmpty.toList (Toml.unKey key)`) and its own export-list edit for `previewPortPresenceRefusal` — `HashMap` is already imported | Feasibility r4 | DoD 4 names both (`Data.List.NonEmpty`, the `Security.hs` export list) |
| 2 | `Serve.hs` needs `doesFileExist` (its import list has no `System.Directory` confirmed) to read `config.toml` | Feasibility r4 | DoD 5 names the `System.Directory (doesFileExist)` import |
| 3 | `ConfigSpec.hs`'s `Seal.Gateway.Config` import list must expose `defaultGatewayConfig` for the new case | Feasibility r4 | DoD 3 names it |

## What this builds

`[gateway] preview_port` — a pinned port for the preview origin's listener,
with the default rule the requirements fix: unset → the gateway's `port` + 1,
falling back to an OS-chosen port only when that port cannot be bound; a set
`preview_port` is pinned (no fallback); an unparsable value is a boot refusal
in `security.toml` **and** in a legacy `config.toml` `[gateway]` table.

The outcome of the bind is typed (`PreviewBind` / `PreviewBindError` /
`BindFailClass`), classified once from the `IOException`, and logged by
`runPreviewOrigin` itself (which gains a `SealLogger`). `bindPreviewSocket` is
total on `pbPort /= gcPort`. The avoid/retry logic lives in a pure-ish
`previewOriginPlan` over an injected `BindAttempt`, so every arm is testable
without a real port clash.

## Order

`WU-1 → WU-2 → WU-3 → WU-4 → WU-5` — **each WU leaves the tree compiling and
its own tests green.**

Why this order:

- **WU-1 is one commit on purpose.** A new field in `PartialGatewayConfig`
  breaks every record literal and both positional constructors under `-Werror`;
  the `runPreviewOrigin` signature change (the `SealLogger` parameter) breaks
  `Serve.hs:1071` and `SitePreviewOriginSpec.hs:472` until both are updated;
  `sampleSecurityConfig` gaining `Just 8444` turns `TemplatesSpec`'s leaf-key
  guard red until `config/templates/security.toml` documents the key. All of
  that lands together (design §8).
- **The mint/health assertions (WU-2) come after the plan/bind cases (WU-1)**
  because they need a preview origin actually bound; the plan/bind cases use
  the `BindAttempt` seam and need no socket.
- **Docs (WU-3), e2e stride (WU-4), the manual run (WU-5)** — no code depends on
  them, and the guard in WU-1 is what forces the template line early.

---

## WU-1 — config surface, decode refusal, bind plan, boot checks (one commit)

**Depends on**: none.

**DoD**
1. `GatewayConfig` gains `gcPreviewPort :: Maybe Int` (`Gateway/Config.hs:45`,
   beside `gcPort`), `defaultGatewayConfig` sets it to `Nothing` (`:74`),
   `PartialGatewayConfig` gains `pgcPreviewPort :: Maybe Int` (`:206`),
   `gatewayConfigCodec` reads `Toml.dioptional (Toml.integer "preview_port")`
   with the same `fromIntegral` dimap as `port` (`:161`), and
   `withGatewayDefaults` copies it through **unresolved** (`:226`).
2. `Config/Migrate.hs`'s `gatewayKeys` (`:127-131`) adds `"preview_port"`.
3. `previewPortConfigError :: GatewayConfig -> Maybe Text` in
   `Gateway/Config.hs`, exported from the module (`Config.hs:12-27`), returning
   `Just` for: `Just p` with `p < 1 || p > 65535`; `Just p` with
   `p == gcPort cfg` (both messages exactly as design §3, the second line
   carrying the fix; the 65535 variant where the gateway port is 65535).
   `ConfigSpec` (`test/Seal/Gateway/ConfigSpec.hs`; its `Seal.Gateway.Config`
   import list must expose `defaultGatewayConfig`) cases: `defaultGatewayConfig`
   → `Nothing`; `Just 8444` with `gcPort = 8443` → `Nothing`; `Just 8443` with
   `gcPort = 8443` → `Just` naming `preview_port` and `8443`; `Just 0`,
   `Just (-1)` and `Just 65536` → `Just` containing the offending value (`"0"`,
   `"-1"`, `"65536"`), naming `1`, `65535` and the fix; `Just 65535` with
   `gcPort = 65535` → the second line says the OS chooses. Also the **codec**
   (`gatewayTableCodec`) cases: `preview_port = 9444` → `pgcPreviewPort = Just
   9444`; absent → `Nothing` (**assert `Nothing`, not a number** — pins
   `Maybe`).
4. **One pure helper carries both halves.** `Seal.Config.Security` exports
   `previewPortPresenceRefusal :: Toml.TOML -> Maybe Text`, built on the
   **value-carrying AST walk the repo already has** (`Config/File.hs:340-373`,
   `contextSectionMalformed`'s `dotted` / `inTable` / `subTable` shape — not
   `tomlKeyPaths`, which returns paths only): collect the `AnyValue` of the
   three spellings straight out of `Toml.tomlPairs` / `Toml.tomlTables`
   (a bare top-level `preview_port`, a `[gateway]` table's `preview_port`, and a
   sub-table `[gateway.preview_port]`), classify each with a constructor match
   (`Toml.Integer _` ⇒ a whole number; `Toml.Text _` ⇒ quoted as typed;
   `Toml.Double _` ⇒ its literal; anything else ⇒ the fixed words `not a
   number`; never `show` of the `AnyValue`; no `Toml.match*` call needed). The
   fix line's `port + 1 (8444)` and the 65535 variant are derived **inside the
   helper from the same document** (`pgcPort` of its `[gateway]` table, else
   `8080`) — no second parameter (§0 r2 Feas #2). `decodeSecurityConfig`
   (`Config/Security.hs:509-528`) calls it when the path is present while
   `scGateway`'s `pgcPreviewPort` is `Nothing` (a bare key leaves
   `scGateway = Nothing` — the helper is what refuses it) and answers `Left`.
   `Security.hs`'s export list gains the helper and its import list gains
   `Data.List.NonEmpty` (`HashMap` is already imported). `SecuritySpec` cases
   (beside the `untrusted_execution` presence tests):
   bare `preview_port = "8444"` → `Left` containing `preview_port` and `8444`;
   `[gateway]\npreview_port = "8444"` → `Left` (its fix line says
   `port + 1` for that document's port); dotted `gateway.preview_port = "8444"`
   → `Left`; fractional `[gateway]\npreview_port = 8444.5` → `Left`; a
   non-scalar `[gateway]\npreview_port = [1, 2]` → `Left` with `not a number`;
   **`[gateway]\npreview_port = 8444` → `Right` with `pgcPreviewPort = Just
   8444`**; a bare `preview_port = 8444` → `Right` with `scGateway = Nothing` (a
   stray top-level key is not gateway config — §0 r2 Feas #1); absent →
   `Right` with `Nothing`. `Migrate.hs:57-61`'s explicit `Seal.Config.Security`
   import list gains the new name (§0 r2 Feas #3).
5. **The legacy `config.toml` half — an exported testable function.**
   `Seal.Config.Migrate` exports `legacyPreviewPortError :: Text -> Either Text
   ()` (added to `Serve.hs:89`'s explicit `Seal.Config.Migrate` import list; and
   `System.Directory (doesFileExist)` added to `Serve.hs`'s imports for the read) (pure, over `config.toml`'s text: parse it, then `previewPortPresenceRefusal`
   — the **same** helper as DoD 4 — answering `Left` with a message naming the
   key, the value and `config.toml`). `Serve.hs`, after `migrateSecurityConfig
   paths` (`:235`), reads `config.toml` when it still carries `[gateway]` and
   refuses at boot on `Left` (design §3 item 3). **Why the table is still
   there**: with `"preview_port"` in `gatewayKeys` (DoD 2), `gatewayTableSurvives`
   (`Migrate.hs:156-168`) requires every raw leaf path to be in the re-encoded
   table; an unparsable value is not re-encoded, so it returns `False`,
   `warnUndecodableGateway` (`:302-308`) warns and moves/strips nothing, and
   `config.toml` keeps its `[gateway]` table for this check. One `MigrateSpec`
   case pins that chain: legacy bad value + otherwise migratable table → no
   `security.toml` written, `config.toml` unchanged, `legacyPreviewPortError` →
   `Left`. `MigrateSpec` calls
   `legacyPreviewPortError` directly: `[gateway]\npreview_port = "8444"` →
   `Left` naming `preview_port`, `8444` and `config.toml`; the float
   `[gateway]\npreview_port = 8444.5` and the array `[gateway]\npreview_port =
   [1, 2]` → `Left` too (the shared `previewPortPresenceRefusal` catches them);
   `[gateway]\npreview_port = 8444` → `Right ()`; no `preview_port` → `Right ()`.
6. `SitePreviewOrigin.hs` gains, exported from the module (`:30-41`, and the
   header comment's "ephemeral port" paragraph `:104-117` rewritten):
   `previewPortPlan :: GatewayConfig -> [Int]`; `BindFailClass` (four
   constructors incl. `BindAlreadyInUse`); `PreviewBindError`
   (`PreviewPortInUse Int | PreviewBindFailed BindFailClass Int |
   PreviewAvoided Int`); `PreviewBind { pbSocket :: Socket, pbPort :: Int }`;
   `type BindAttempt = Int -> IO (Either BindFailClass Socket)`; `bindAttempt ::
   String -> BindAttempt` (the existing `getAddrInfo` / `openSocket` /
   `ReuseAddr 1` / `bind` / `listen 8` sequence — `close` added to the
   `Network.Socket` import list for the failure path; the new imports
   `Control.Exception (try, IOException)` and `System.IO.Error
   (isAlreadyInUseError, isPermissionError, ioeGetErrorType, IOErrorType (..))`
   — precedent `FileExplorer.hs:30,50` — are named; an empty `getAddrInfo`
   answer is `Left BindOtherFailure`, never a partial bind; the class chosen
   from `isAlreadyInUseError` / `isPermissionError` / the error type);
   `pbPort` is read from the bound socket with `socketPort` (kept, still used —
   never the plan entry, which for the `0` entry would report `0`);
   `previewOriginPlan :: BindAttempt -> [Int] -> Int -> IO (Either
   PreviewBindError PreviewBind)` (rules 1-4 of design §4: walk every entry
   `p >= 0`; `Right` with `p > 0 && p == avoid` closes and gives
   `Left (PreviewBindFailed BindOtherFailure p)`; a pinned plan stops at the
   first failure with no retry; a defaulted plan continues to the next entry;
   the `0` entry retries at most 3 times on `avoid`, then `PreviewAvoided`);
   `bindPreviewSocket :: String -> GatewayConfig -> IO (Either PreviewBindError
   PreviewBind)` wiring `bindAttempt host` and `gcPort cfg` into
   `previewOriginPlan`, total on `pbPort /= gcPort` else `Left`.
7. `runPreviewOrigin :: SealLogger -> GatewayConfig -> ApiDeps ->
   PreviewOriginHandle -> IO ()` (`SitePreviewOrigin.hs`; new imports
   `Seal.Logging.Logger (SealLogger, logIO)` **and** `Katip (Severity (..), ls)`
   — the logger module exports no `Severity`/`ls`, precedent `Serve.hs:41`;
   logger-parameter precedent `gatewayApp` `Server.hs:69`, `runGateway`
   `Server.hs:316-323`): `Left err` → log the `WarningS` line for that error
   (design §4 table + `phraseSlot` class→phrase/fix), return without throwing;
   `Right pb` → `setPreviewOriginBase h (previewOriginAt cfg host (pbPort pb))`, log
   the `InfoS`/`WarningS` outcome line (fallback / 65535 / listening), serve
   with the unchanged TLS branch. Both call sites updated: `Serve.hs:1071`,
   `test/Seal/Gateway/SitePreviewOriginSpec.hs:472` (`withPreviewOrigin` gains
   a logger and a `GatewayConfig`; capture-scribe helper **copied** from
   `test/Seal/Command/ShutdownSpec.hs:45-68`).
8. `Serve.hs` refuses at boot beside `tlsConfigError` (`:293`), adding
   `previewPortConfigError` to its explicit `Seal.Gateway.Config` import list
   (`:121`):
   `previewPortConfigError gwCfgAccess` → `logIO logger ErrorS ("gateway: " <>
   ls err)` then `ioError (userError …)`, before anything binds.
9. `SitePreviewOriginSpec.hs` cases (with the capture-scribe helper):
   `previewPortPlan` (set → `[p]`; unset 8443 → `[8444, 0]`; unset 65535 →
   `[0]`); pinned honoured (port from `RawHttpServer.freePort` → base URL ends
   `:<p>` and answers HTTP); pinned taken (hold a listener on `p`;
   `runPreviewOrigin` returns with base URL `Nothing`; log contains the port,
   `preview_port`, `already in use`; **mutation check**: remove the catch-and-log
   → fails); pinned other failure (non-local `gcHost = 192.0.2.1` → log says it
   could not be bound, names `preview_port`, not "already in use", no
   `Exception`/`IOException`/`user error`); default taken → fallback (listener
   on `q`, `gcPort = q - 1` → binds an OS port ≠ `q` and ≠ `q - 1`; log has the
   "already in use … listening on `<bound>` instead" sentence; **mutation
   check**: remove the fallback arm → fails; and `previewOriginBaseUrl` ends in
   `:<bound>`, not in `:<q>` — Done-when #2's "the link names that port");
   default free (`gcPort = q - 1`, `q` free → bound port is exactly `q`); `port = 65535` → an OS port, no
   "already in use" text; fake-attempt arms (a default plan whose first entry
   fails `BindPermissionDenied` falls through to the `0` entry; a pinned plan
   whose entry fails `BindPermissionDenied` gives `Left (PreviewBindFailed
   BindPermissionDenied p)` and no retry; a fake handing out `gcPort` once then
   a free port retries and answers the free port; one that always hands out
   `gcPort` answers `Left (PreviewAvoided gcPort)` after 3 attempts);
   `bindPreviewSocket` total (`pbPort pb /= gcPort cfg`). The
   fake-attempt arms build their own sockets (`openSocket`/`bind`/`listen` on
   port `0` + `getSocketName`, or wrapping `RawHttpServer.freePort` — it
   exports only `freePort`, `listener` is module-local); the pinned-other
   specimen states `gcPreviewPort = Just p` with `gcHost = 192.0.2.1` (a
   defaulted plan would fall through to the `0` entry and fail there too); a
   defaulted plan whose `0` entry also fails carries `0` in the error and its
   message says `an OS-chosen port`, not `port 0`.
10. All arity sites updated: `src/Seal/Command/AccessControl.hs:814`
    (`emptyGateway` gets `pgcPreviewPort = Nothing`),
    `test/Seal/Gateway/ConfigSpec.hs:73,81,91`,
    `test/Seal/Config/TemplatesSpec.hs:383` (`sampleSecurityConfig` gets
    `pgcPreviewPort = Just 8444`), `test/Seal/Config/SecuritySpec.hs:450`,
    `test/Seal/Command/AccessControlSpec.hs:179,193,385`, and the two
    **positional** constructors at `test/Seal/Command/AccessControlSpec.hs:262`
    and `:289`.
11. `config/templates/security.toml` gains the commented `# preview_port =
    8444` under `[gateway]` (default = port + 1, OS fallback, firewall
    sentence). The `TemplatesSpec` leaf-key guard (`:135-138`) goes green here.
12. **Done-when #6 — `configure` preserves `preview_port`.** Stated:
    `applyGatewayDeltas` (`Command/AccessControl.hs:754-758`) is a record
    update, so `pgcPreviewPort` survives `configure` by construction, and
    `emptyGateway` (`:814`) sets it to `Nothing` so an install with no `[gateway]`
    section stays unset. Two `AccessControlSpec` cases (`describe "configure"`,
    `:235`): `configure --port 9000` on a `security.toml` carrying `preview_port
    = 9444` keeps `preview_port = 9444` in the written file; on one without it
    writes no `preview_port`.
13. `make check` green (`cabal build all` `-Werror`, `cabal test`, `hlint` no
    hints).

**File scope**
- `src/Seal/Gateway/Config.hs`
- `src/Seal/Config/Migrate.hs`
- `src/Seal/Config/Security.hs`
- `src/Seal/Gateway/SitePreviewOrigin.hs`
- `src/Seal/Command/Serve.hs`
- `src/Seal/Command/AccessControl.hs`
- `config/templates/security.toml`
- `test/Seal/Gateway/ConfigSpec.hs`
- `test/Seal/Config/SecuritySpec.hs`
- `test/Seal/Config/MigrateSpec.hs`
- `test/Seal/Config/TemplatesSpec.hs`
- `test/Seal/Command/AccessControlSpec.hs`
- `test/Seal/Gateway/SitePreviewOriginSpec.hs`

---

## WU-2 — the mint and `/api/health` carry the bound port; the boot-refusal wiring is asserted

**Depends on**: WU-1.

**DoD**
1. `SitePreviewOriginSpec.hs`: a mint over a preview origin bound on a chosen
   port answers `url` and `origin` containing `:<port>` (Done-when #1/#2), and
   the same over a **fallback** origin (bind with `gcPort + 1` occupied) — the
   mint's `url` contains the OS-chosen port (§0 r2 #2).
2. `SitePreviewOriginSpec.hs`: the `/api/health` body carries
   `"previewOrigin":"http://127.0.0.1:<port>"` for the bound port (Done-when #1).
3. **Done-when #4's second half**: an `ApiFilesSiteSpec.hs` case — with
   `adPreviewOrigin` on a handle whose base URL is still `Nothing` (the state a
   pinned-port failure leaves), `POST /api/files/site-preview` answers 503
   (`API.hs:4799-4803`), which is what makes *Open in new tab* absent
   (`siteTab.ts`'s `phase: 'off'`). The existing `ApiFilesSiteSpec` "serving a
   site" cases (in-pane, gateway origin) are **unmodified** and are the
   in-pane regression gate; the existing `SitePreviewOriginSpec` cases are the
   TLS/origin-boundary regression gate — neither is edited, so a regression
   shows as a red existing test.
4. `test/Seal/Command/ServeWiringSpec.hs`: call-site assertions built on the
   file's own helpers (`lineOf`/`firstLineContaining` over `codeLines`,
   `:105-129`). **Every needle is argument-bearing**, as the file's own
   precedent does (`mkOllamaProbes ` / `resolveContextThreshold cfg`) and as
   `lineOf` requires — it scans import lines too, and the import at
   `Serve.hs:121` / `:89` contains the bare name (§0 r2 Feas #1-2):
   `lineOf "previewPortConfigError gwCfgAccess" src` is present and `<`
   `lineOf "runPreviewOrigin logger" src`; `lineOf "legacyPreviewPortError " src`
   is present and `>` `lineOf "migrateSecurityConfig paths" src`. Each presence
   assertion is `shouldSatisfy isJust`, so a rename or a removed call fails
   loudly, never vacuously.
5. `make check` green.

**File scope**
- `test/Seal/Gateway/SitePreviewOriginSpec.hs`
- `test/Seal/Gateway/ApiFilesSiteSpec.hs`
- `test/Seal/Command/ServeWiringSpec.hs`

---

## WU-3 — docs

**Depends on**: WU-1 (the template line is already there).

**DoD**
1. `docs/web-access-control.md`, after the `[gateway]` block (`:91-102`): the
   site preview listens on a second port — the gateway's `port` + 1, or
   `preview_port` when set — open it on the firewall for *Open in new tab*;
   when the default is taken the log names the OS-chosen port and
   `preview_port` pins it; `preview_port = port` is a boot refusal.
2. `make check` green.

**File scope**
- `docs/web-access-control.md`

---

## WU-4 — the e2e port stride

**Depends on**: WU-1.

**DoD**
1. `frontend/e2e/fixtures.ts:37` strides the worker gateway ports:
   `BASE_PORT + 1 + workerInfo.parallelIndex * 2` (today stride 1, so worker
   0's default preview port is worker 1's gateway port). The two stale comments
   go with it: `frontend/e2e/fixtures.ts:8-9` and
   `frontend/playwright.config.ts:7`.
2. `make check` green.

**File scope**
- `frontend/e2e/fixtures.ts`
- `frontend/playwright.config.ts`

---

## WU-5 — the manual run, the issues, the PR

**Depends on**: WU-1..WU-4.

**DoD**
1. `make check` green; the frontend's checks included (`npm run test`,
   `npm run lint`), `test:browser` if the environment allows.
2. **A person runs it** (Done-when #8): `seal serve` on a real gateway with
   `preview_port` set (the palermo-style case), open *Open in new tab* on an
   `.html` file in the Files page and see the page load. Record the result in
   the PR's *How this was verified* — or name what was not run and why.
   (This is the developer's machine here — the palermo firewall itself is the
   operator's to open.)
3. The two pre-existing issues are filed: `Migrate.hs` `gatewayKeys` missing
   four codec keys, and `SitePreviewOrigin.hs`'s `socketPort` matching only
   `SockAddrInet` (IPv6 `host`).
4. PR #511 marked ready (`gh pr ready`), the body updated with the
   implementation's *User impact*, *How this was verified* (the manual run
   above) and *Security*.

**File scope**
- (none in code)

---

## Verification commands (every WU)

```bash
make check                # cabal build all -Werror + cabal test + hlint + frontend unit tests/lint
cabal test --test-option=--match="Seal.Gateway.SitePreviewOrigin"   # focused, when iterating
```

## Rollback

Reverting is safe: a binary without this change has no `preview_port` key in
its gateway codec, and a key the codec does not read is ignored by the decode —
a `security.toml` that carries `preview_port` still boots on the old binary, and
the preview origin goes back to an OS-chosen port. No migration or data change
exists to undo.

## Out of scope (from the requirements)

- The OS firewall itself; a reachability probe or UI message about a blocked
  port; a `--preview-port` flag on `seal access-control configure`; a separate
  `preview_host`; any change to the in-pane (gateway-origin) preview.
