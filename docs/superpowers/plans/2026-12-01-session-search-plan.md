# Agent-usable session search — Implementation Plan

**Requirements**: `docs/superpowers/requirements/2026-12-01-session-search-agent-usable-requirements.md` (frozen, approved 2026-12-01)
**Design**: `docs/superpowers/specs/2026-12-01-session-search-design.md` (rev 15, gate complete on 4 of 5)
**Branch**: `session-search/agent-usable-requirements`

---

## Work unit decomposition

Dependency graph (from design §7):

```
WU-1 (Injection)  ─┐
WU-2 (ConvIndex)  ─┴─→ WU-3 (engine)  ─┬─→ WU-4 (schema+filters) ─┐
                                       └─→ WU-5 (render+widen)    ┴─→ WU-6 (integration)
```

PR split (design §7): **PR-1** = WU-1 + WU-2; **PR-2** = WU-3 + handle widening;
**PR-3** = WU-4 + WU-5 + WU-6.

---

### WU-1 — `Seal.Agent.Injection`

**Depends on**: none
**PR**: PR-1
**File scope**:
- `src/Seal/Agent/Injection.hs` (new)
- `src/Seal/Agent/Loop.hs`, `src/Seal/Agent/ContextTruncation.hs`,
  `src/Seal/ISA/Ops/Agent.hs`, `src/Seal/Command/Skill.hs`,
  `src/Seal/Gateway/Send.hs` (constants only)
- `test/Seal/Agent/InjectionSpec.hs` (new)
- `test/Seal/Agent/ContextTruncationSpec.hs`
- `seal-harness.cabal`, `test/Main.hs`

**DoD**:
1. `Injection` is a closed ADT with five constructors (`InContinuation`,
   `InTruncationNotice`, `InCompletion`, `InSkillFollowUp`, `InIdleWake`).
2. `classifyInjected (injectionMarker i) == Just i` for every `i` (QuickCheck).
3. `isHarnessAuthored` is true for each marker and false for ordinary prose,
   including a message merely *containing* `"[System:"` mid-string.
4. Each of the five marker literals is pinned **verbatim** in a test written
   BEFORE the constants are redefined.
5. `ContextTruncationSpec` asserts the literal, not the imported constant.
6. `idleWakeText` is the new `"[harness: idle wake]"` string; `Send.hs` uses it.
7. `Author`, `MessageContext`, `classifyMessage` are exported.
8. `make check` green.

**Red-first order**: write the five literal assertions (they fail — the module
does not exist) → define the module and rewire → the literals now pass.

---

### WU-2 — `readConvIndexed`

**Depends on**: none
**PR**: PR-1
**File scope**:
- `src/Seal/Transcript/ConvIndex.hs`
- `test/Seal/Transcript/ConvIndexSpec.hs`

**DoD**:
1. `readConvIndexed :: FilePath -> FilePath -> Int -> Int -> IO (Either Text [(Int, A.Value)])`.
2. Pairing happens before **both** the `filter (not . BS.null)` and the decode,
   so a malformed line does not shift its neighbours' indices.
3. A malformed line between two valid ones ⇒ survivors keep true absolute indices.
4. Empty range ⇒ `Right []`.
5. Missing index or missing conversation file ⇒ `Left`.
6. A range whose end exceeds the line count clamps rather than erroring.
7. Torn-tail case: a truncated final line ⇒ earlier indices unaffected.
8. Reads via `BS.hGet` on an explicit fd (does not inherit `readByteRange`'s short read).
9. `make check` green.

---

### WU-3 — the engine

**Depends on**: WU-1, WU-2
**PR**: PR-2
**File scope**:
- `src/Seal/Session/Search.hs` (rewrite)
- `src/Seal/Core/Backends.hs`, `src/Seal/Core/TurnEngine.hs` (handle widening)
- `src/Seal/ISA/Ops/Session.hs` (`renderBlock = snippetText` only)
- `test/Seal/Session/SearchSpec.hs` (rewrite + `referenceSearch`)

**DoD** (one red test per row, from design §7):

| DoD | Test |
|---|---|
| 1 | `snippetText b == renderBlock b` for all four `ContentBlock` constructors, incl. empty content and `[tool error]` |
| 2 | user text matches under `FilterUser`; assistant text does not |
| 3 | tool-result text does not match under `FilterUser`, does under `FilterAny` |
| 4 | `"[subagent x completed] …"` does not match under `FilterUser` |
| 5 | continuation prompt does not match under `FilterUser` |
| 6 | idle-wake message does not match under `FilterUser`, does under `FilterAny` |
| 7 | a human message of exactly `"."` **does** match under `FilterUser` (the §3.4 regression) |
| 8 | three user occurrences ⇒ `shTotal == 3`, `length shHits == 3` |
| 9 | seven occurrences, `sqMaxSnippets = 3` ⇒ `shTotal == 7`, 3 hits |
| 10 | one message with two matching blocks ⇒ **one** hit |
| 11 | `hitIndex` for a known line equals its true line number |
| 12 | secret-op tool result ⇒ snippet is `<redacted:secret>` |
| 13 | **query matching only secret-result bytes ⇒ `shTotal == 0`, no row** |
| 14 | **`shOtherAuthor == 0` for the secret-byte query, under BOTH `FilterUser` and `FilterAny`** (Security #76) |
| 15 | **prefix sweep: no single-char extension changes `shTotal`** |
| 16 | tool-call **arguments never appear** in any snippet |
| 17 | child transcript's first message does not match under `FilterUser` |
| 18 | description-only match: absent under `FilterUser`, present under `FilterAny` |
| 19 | query spanning a JSON escape matches (matcher semantics) |
| 20 | benchmark: p95 < 2s over 200 seeded sessions / ~50 MB |

**Property test**: `searchTranscriptDir q dir == referenceSearch q messages`,
with `referenceSearch` a separate whole-file unbatched implementation in `test/`.
Generator guarantees: >`searchBatchSize` lines, ≥1 malformed line, ≥1
multi-block message, and a secret-op `CbToolUse` in batch N whose `CbToolResult`
lands in batch N+1 with a query matching its bytes. Property runs under **each**
`AuthorFilter`.

---

### WU-4 — schema + filters

**Depends on**: WU-3
**PR**: PR-3
**File scope**:
- `src/Seal/ISA/Ops/Session.hs` (schema, `authorizeManage`, `matchesFilters`)
- `test/Seal/ISA/Ops/SessionSpec.hs`

**DoD**:
1. All new fields present: `from`, `sessions`, `repo`, `channel`, `agent`,
   `since`, `before`, `archived` (string-or-boolean), `include_children`, `limit`.
2. `from` rejects an unknown value at authorize time.
3. Malformed `since`/`before`/`sessions` id ⇒ error result, not silent no-match.
4. `limit` clamps to `[1,50]`; `query` capped at 500 chars.
5. Each of `repo`/`channel`/`agent`/`since`/`before`/`sessions` narrows a fixed
   fixture set to the expected ids (table-driven, via exported `matchesFilters`).
6. `archived` three-way (`active`/`archived`/`both`) works; the legacy boolean
   maps `true`→archived, `false`→active.
7. `include_children` tested **both ways** — `false` excludes a seeded child;
   `true` returns it as a locatable row carrying `[child of <parent>]`.
8. The two `sessions` interactions: archived session invisible unless
   `archived` includes archived; child id invisible unless `include_children`.
9. `make check` green.

---

### WU-5 — rendering + handle wiring

**Depends on**: WU-3, WU-4
**PR**: PR-3
**File scope**:
- `src/Seal/ISA/Ops/Session.hs` (render, `orRecorded`, `toDesc`, legacy shim)
- `src/Seal/Core/TurnEngine.hs` (child registry line)
- `test/Seal/ISA/Ops/SessionSpec.hs`

**DoD**:
1. Rendered block matches design §6.3 exactly (golden text, not `isInfixOf`).
2. Row cap honours `limit`; footer shows `(showing N of M sessions — …)` when cut.
3. `orRecorded` contains no snippet substring.
4. Lineage still excluded (DoD 7) and the lineage string carries **no count**.
5. All **7 empty states** render their own distinct string (table-driven).
6. **Filter echo** emits real schema keys — including `include_children`, not
   `children` — in the pinned order, defaults omitted, `+n more` past 4.
7. Empty-state precedence: state 1 (`from: user` miss) wins when `from = user`.
8. **`from: user` miss renders a count from a fixture where a session matched
   only in tool results** — proving `shOtherAuthor` has a reachable producer.
9. **Legacy shim: `SESSION_SEARCH archived=true` still returns ARCHIVED sessions.**
10. Description clamped/collapsed; a description containing `"\nhits: 99\n#7 [user] "`
    creates no forged row.
11. `toDesc` matches the literal string in design §6.5 (golden-tested).
12. DoD 8: `csName`/`csAliases` for the specs this PR touches are unchanged.
13. `sessionSearchOp` delegates to the same `handleSearch`; child registry gains
    `sessionManageOp`.
14. `make check` green.

---

### WU-6 — integration

**Depends on**: WU-5
**PR**: PR-3
**File scope**: `test/Seal/ISA/Ops/SessionSpec.hs`,
`test/fixtures/session-search/seed.sh` (new)

**DoD**:
1. End-to-end through `sessionManageOp`: two sessions, one matching only in
   assistant text and one in user text; `from: user` returns only the second.
2. **search → `get around_index`** round trip on a transcript with a malformed
   line: a `hitIndex` from search, fed to `get around_index`, shows the hit — or
   the limitation is recorded explicitly.
3. Fixture script exists at `test/fixtures/session-search/seed.sh`, seeds the
   nine classes in design §7b plus contrast fixtures, and fixture 8 carries the
   paired `CbToolUse`.
4. `make check` green.

---

## Human verification (required before the PR is marked ready)

Run `test/fixtures/session-search/seed.sh`, then by hand:

| Step | Proves |
|---|---|
| ask in Telegram: "find where I asked about X" | DoD 1 |
| same in Signal — **or record as not-verified** (`signal-cli` absent, `flake.nix:123`) | DoD 1 |
| `SESSION_MANAGE action=search from=user` via `/call` over the fixtures returns only the user-text session | DoD 2 |
| take a `#N`, call `get around_index=N`, confirm it is the hit | DoD 3 |
| `hits:` matches a manual count | DoD 4 |
| each filter narrows visibly (contrast fixtures present) | DoD 5 |
| searching the fake secret, whole and every 4-char prefix, returns zero hits | DoD 6 |
| search from inside a session does not list it | DoD 7 |
| `/help` unchanged | DoD 8 |
| description session present under `from=any`, absent under `from=user` | DoD 9 |
| child session absent unless `include_children` | DoD 10 |

Plus a timed run on a realistic store, reported in the PR.

---

## Risks

| Risk | Mitigation |
|---|---|
| Engine slower than `rg -l` | ASCII prefilter; batched windows; WU-3 benchmark asserts p95 < 2s / 200 sessions |
| Handle widening touches many call sites | Compiler-driven under `-Werror`; confined to PR-2 |
| Marker literals drift | `InjectionSpec` pins literals verbatim, red-first |
| `from: user` false positives | Accepted, narrow; `InIdleWake` no longer exact-matches `"."` |
| `get`'s index divergence on malformed transcripts | Pre-existing; WU-6 pins the behaviour, issue filed |

---

## Out of scope (from the frozen baseline)

Semantic/embedding search · cross-conversation routing · rate limiting ·
tool-call argument redaction (#381) · the web frontend · re-indexing history.
