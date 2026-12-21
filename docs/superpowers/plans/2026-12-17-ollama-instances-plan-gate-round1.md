# Plan Review Gate — round 1

**Plan**: `docs/superpowers/plans/2026-12-17-ollama-instances-plan.md`
**Reviewers**: Feasibility (architect-agent), Completeness (test-automator-agent),
Scope & Alignment (product-manager-agent) — fresh instances, no cross-visibility.

| Reviewer | Verdict |
|---|---|
| Completeness | **FAIL** — 2 blocking issues |
| Scope & Alignment | **FAIL** — 2 blocking issues |
| Feasibility | (pending — report below records the round as a whole; a revised plan goes to three fresh reviewers) |

Both FAILs independently named **the same two defects**, which is the strongest
signal the gate produces.

## Blocking issues (merged)

### B1 — Constraint 1 is half-implemented: a stored key is never sent

Requirement Constraint 1: *"A key typed in the form is stored and **sent as a
bearer token**; an empty one is not an error."*

Design §4.2's `resolveOllamaInstance` passed `Nothing` as the key on the
`hostKindFor baseUrl /= OhCloud` branch, so a key stored for a LAN/remote
instance was **discarded at resolution** — and §4.3 reported that instance
`keyless`. Every plan test (5, 8, 8c) asserted the *absence* of an
`Authorization` header; nothing asserted a keyed instance sends its own key.

**Fixed**:
- §4.2 now probes the vault **first** and passes the key to `mkOllama` on any
  host; only with *no* key does the host decide (cloud → `Left`, else keyless).
- §4.3's auth status is **probe-first**: key present → `api-key` (both host
  kinds); locked → `vault-locked`; no key → `keyless` (non-cloud) / `none`
  (cloud). A table records all six cells.
- Design tests added: **6b** (keyed LAN instance sends `Authorization: Bearer`,
  with test 5 as the negative control), **6c** (keyed cloud host), **6d** (no
  key at cloud → `Left`), **6e** (`VaultLocked` on a non-cloud address →
  keyless, not an error), **6f** (auth-status matrix).
- §7.3's keyless sentence now fires only when the instance has **no key
  stored**, so "This Ollama needs no key." is true.
- Plan WU2 RED/GREEN updated to match.

### B2 — WU5's `changeProblem` widening changes the generic kind, which Constraint 6 forbids

Plan WU5 said `changeProblem` refuses an empty address for a
`requiresBaseUrl` provider, and test 22c asserted it for **both** kinds. Today
clearing that box and pressing Save is a silent no-op. Turning that into a new
error sentence for a provider created with **OpenAI-compatible (your own
server)** is a user-visible behaviour change for a kind Constraint 6 says must
not change — and a design note cannot correct a frozen baseline.

**Fixed**:
- The check is scoped: `p.type === 'ollama' && p.name !== 'ollama'` — **not**
  `requiresBaseUrl` (which matches the generic kind too).
- Test 22c now asserts the instance kind refuses, **and** that the generic
  kind's behaviour is unchanged (guard).
- The generic kind's gap is recorded as **PRE-EXISTING** in §12 and in the
  plan's Risks, and listed under "Deliberately not done". Filed separately.

## Non-blocking, taken

- **A UI-level test for Done-when 1** (Completeness issue 2's observation):
  nothing verified that the New provider form *renders* Name/Address/key/model
  for the instance kind — they are gated by `custom`
  (`NewProviderEditor.tsx:50-65`). Design **23a** + a new
  `NewProviderEditor.test.tsx`.
- Done-when 4's "address exactly as typed": test 22b asserts the request body
  side; the gateway side is design 16.
- Scope reviewer nit: the Risks section referred to "test 24's layout" when the
  gateway tests stop at 20 — corrected.

## Bucket counts (round 1)

| Bucket | Count |
|---|---|
| IN SCOPE — plan defect | 2 (B1, B2) + 3 non-blocking |
| PRE-EXISTING | 2 (the SSRF floor; the generic-kind `changeProblem` gap) |
| CONSTRAINT CORRECTION | 0 |
| NEW REQUIREMENT | 0 |

Round 2 goes to three **fresh** reviewer instances on the revised plan.

---

# Plan Review Gate — round 2 (fresh reviewer instances)

| Reviewer | Verdict |
|---|---|
| Completeness | **FAIL** — 2 blocking issues |
| Scope & Alignment | **FAIL** — 2 blocking issues |
| Feasibility | timed out (600 s) |

Round 1's two blockers were confirmed closed. Round 2 found four more.

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | Design test 6f had no home: `providerAuthStatusByName` (`API.hs:5538`) is **not exported** (`module Seal.Gateway.API` export list), so it can only be asserted over HTTP — WU2's Files could not host it | Completeness B1 | IN SCOPE | WU2 no longer touches it; **WU4 owns** 6f + its Files name `:5538` |
| 2 | Design 4d's third clause (`providerAuthStatusByName → "none"`) was dropped from the plan | Completeness B2 | IN SCOPE | moved to WU4 with 6f |
| 3 | Constraint 1's **"stored"** half had no test: no WU4 test POSTs `api_key` for `type:"ollama"` and asserts it lands at `PROVIDER_APIKEY_<NAME>`; no WU5 test asserts `newProviderBody` includes the typed key | Scope B2 | IN SCOPE | added design 15b (WU4) + the WU5 body assertion |
| 4 | Decision taken 1 lists **"Not running"** among what a remote instance shows, but a remote refusal is `RdUnknown` by design (`OllamaReadiness.hs:133-135`, asserted by `OllamaReadinessSpec.hs:38-40`) | Scope B1 | **NEW REQUIREMENT → operator** | **Amendment A1** approved 2026-12-17: the list reads Running / No models / Status unknown. Classifier unchanged. Guard test 11b added |
| 5 | `providerInfoJson` (`API.hs:5427`) and its caller `:987-989` missing from WU4's enumeration | Completeness note | IN SCOPE | named |
| 6 | WU3's per-key slots + global ceiling + per-name cache is heavier than Constraint 2 requires; a URL-keyed map would do | Scope note | IN SCOPE (kept) | kept: per-name is the stricter reading of Constraint 2 and needs no exception |

## Round 2 counts

| Bucket | Count |
|---|---|
| IN SCOPE — plan defect | 5 |
| NEW REQUIREMENT (operator sign-off) | 1 (amendment A1) |
| CONSTRAINT CORRECTION | 0 |
| PRE-EXISTING | 0 |

Round 3 goes to three **fresh** reviewer instances on the fully revised plan.

---

# Plan Review Gate — round 3 (fresh reviewer instances)

| Reviewer | Verdict |
|---|---|
| Scope & Alignment | **PASS** |
| Completeness | **FAIL** — 4 blocking issues |
| Feasibility | timed out (600 s, twice) |

Scope & Alignment PASSed: every Done-when item maps to a plan unit and test,
no scope creep, both halves of Constraint 1 have tests, Constraint 6 preserved
(traced through every changed JSON site), no simpler alternative.

Completeness found four gaps, all in the "assertion missing, not work missing"
class:

| # | Finding | Bucket | Action |
|---|---|---|---|
| 1 | Done-when 4's "address exactly as typed" had no **gateway-side** assertion — only the frontend send path (22b). A trim/normalise in `seedCfg` or `providerDetailJsonFor` would leave every test green | IN SCOPE | design 16 now asserts `baseUrl` echoes the typed address; plan WU4 16 updated |
| 2 | WU5 GREEN's "`isCustom` widened" had **no test** — and that predicate is what puts the instance in the Providers list (Done-when 2) | IN SCOPE | design **23e** + plan WU5: `isSetUp`/`splitProviders` put an Ollama instance in `setUp`; `providerPill` gives `No key needed` |
| 3 | design 20 had no file in WU4's declared Files (it is a `FileSpec.hs` decode test) | IN SCOPE | **moved to WU0**; WU0's Files now name `FileSpec.hs`; the fixture note kept |
| 4 | Backward compatibility asserted only on the load side — nothing asserts a `saveRuntimeConfig` round trip of `pcProviderType = Nothing` writes no `provider_type` line | IN SCOPE | design 20 is now **both** directions, in WU0 |

Also recorded: the round-3 scope observation that `ramFor` is classifier-level,
so a *built-in* `ollama` on a remote `base_url` also stops claiming "No model
fits" — Decision 1's own rationale, loopback guarded by test 11.

## Round 3 counts

| Bucket | Count |
|---|---|
| IN SCOPE — plan defect | 4 |
| PASS | 1 reviewer (Scope & Alignment) |
| CONSTRAINT CORRECTION | 0 |
| NEW REQUIREMENT | 0 |

Round 4 goes to three **fresh** reviewer instances on the revised plan.

---

# Plan Review Gate — round 4: **PASSED**

| Reviewer | Verdict |
|---|---|
| Feasibility | **PASS** |
| Completeness | **PASS** |
| Scope & Alignment | **PASS** |

All three reviewers returned PASS on the revised plan, each with a fresh
instance and no knowledge of earlier rounds.

**Feasibility** verified four claims against the tree and found all borne out:
the four paths exist; `adOllamaReadiness` is 6 sites in `API.hs`
(248, 361, 987, 5467, 5639, 5757) + 1 in `Serve.hs` (930); `withHeaders`
(`Ollama.hs:615-617`) emits `Authorization: Bearer` with **no host predicate**
(`:113-116`) — so a stored key really is sent for any host, which is what
design test 6b asserts; and `claimSlot` (`OllamaReadinessProbe.hs:224-227`)
refuses whenever anything holds the slot — which is why the in-flight key is
`(name, url)`.

**Completeness** mapped all nine Done-when items, Constraints 1–7 (C1 both
halves, C7 on the load **and** write side), Decisions 1–3 with amendment A1,
and the eight requested edge cases, then spot-checked five call-site counts by
grep — all matched (7 `adOllamaReadiness` src sites, 17 test files / 40
occurrences, 1 `providerTypeForName` caller, 9 `oprReadiness` sites,
`readinessFields` in-file only).

**Scope & Alignment** confirmed no divergence, zero creep (the Out-of-scope
list checked line by line), no under-scoping, proportionate complexity, and
that Constraint 6 is preserved by tests (7, 9, 22c) rather than by assertion.

## Editorial notes taken (non-blocking)

- The Risks section cited "test 24's layout" for the normalizer-avoiding
  fixture; the layout is design test 20's. Corrected.
- Done-when 6's **name** half has no dedicated assertion — the PUT route is
  addressed by name and has no rename field, so there is no path that could
  rename it. Recorded next to design test 17.

## Gate summary

| Round | Feasibility | Completeness | Scope & Alignment |
|---|---|---|---|
| 1 | timeout | FAIL (2) | FAIL (2) |
| 2 | timeout | FAIL (2) | FAIL (2) |
| 3 | timeout | FAIL (4) | **PASS** |
| 4 | **PASS** | **PASS** | **PASS** |

**PASSED in 4 rounds.** 11 blocking findings merged across the rounds, all
in-scope except one NEW REQUIREMENT (amendment A1, operator-approved) and one
PRE-EXISTING gap (the generic kind's empty-address Save, out of scope by
Constraint 6).
