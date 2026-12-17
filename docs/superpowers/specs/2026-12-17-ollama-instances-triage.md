# Ollama instances — Design Review Gate, round 1 triage

**Design**: `docs/superpowers/specs/2026-12-17-ollama-instances-design.md` (round 1)
**Requirements**: `docs/superpowers/requirements/2026-12-17-ollama-instances-requirements.md` (frozen)

| Reviewer | Verdict | Blockers | Suggestions |
|---|---|---|---|
| Product Manager | NEEDS_REVISION | 4 | 5 |
| CTO | NEEDS_REVISION | 6 | 10 |
| Designer | NEEDS_REVISION | 4 | 1 |
| Architect | NEEDS_REVISION | 3 | 3 |
| Security Design | NEEDS_REVISION | 1 | 4 |

Many findings are the same defect reported by two or three reviewers. Merged
below; **IN SCOPE 26, CONSTRAINT CORRECTION 0, PRE-EXISTING 1, NEW REQUIREMENT 0.**

## Triage

| # | Finding (merged) | Reviewers | Bucket | Action |
|---|---|---|---|---|
| 1 | `GET /api/providers/all` still reports `"openai-compatible"` and passes `Nothing` readiness (`customProviderDetailJson` `API.hs:5500`; `handleProvidersAll` `API.hs:5469`) | PM B2, CTO B1 | IN SCOPE | §3 #6 rewritten; §6.4; §9 |
| 2 | `resolveExistingTarget` (`API.hs:5680`) hardcodes the kind → PUT/DELETE echo the wrong `type` | PM B3, CTO B2 | IN SCOPE | §3 #6, §6.2 |
| 3 | Dropdown label unspecified → renders literal `ollama-instance` (`providers.ts:23`, `NewProviderEditor.tsx:47`) | PM B1, Designer 1, CTO 15d | IN SCOPE | §7 — a label branch, not a `NAMES` entry (that would reserve the word) |
| 4 | Dropdown order unspecified (`providers.ts:92`) | Designer 2 | IN SCOPE | §7 gives the exact list |
| 5 | Address placeholder reads `…/v1` for an Ollama address (`NewProviderEditor.tsx:59`) | PM S5, Designer 3 | IN SCOPE | §7 — placeholder per kind |
| 6 | API-key hint says "server", not "daemon" (`NewProviderEditor.tsx:69`) | Designer 4 | IN SCOPE | §7 — quotes the exact sentence |
| 7 | Per-name readiness is not gated on kind → probes a generic OpenAI-compatible instance's `/api/tags` | CTO B5, Architect 3 | IN SCOPE | §5.2 — `instanceKind` first, `RdPending` with no probe |
| 8 | Global single-flight slot cannot warm N instances; the "address changed" path returns `RdPending` when another instance holds the slot (`OllamaReadinessProbe.hs:216-224`, `:160-175`) | CTO B6, Architect 1, Architect 2 | IN SCOPE | §5.1 — per-key in-flight slots |
| 9 | `pcProviderType` breaks 27 `ProviderConfig` constructions (13 positional, 14 record) — `-Werror` fails the build first | CTO B4 | IN SCOPE | §10 WU0 |
| 10 | `oprReadiness`/`prOllamaReadiness`/`adOllamaReadiness` signature fan-out across tests and `Command/Provider.hs` | CTO B3, Architect 5, Architect 6 | IN SCOPE | §9 (new rows), §10 WU3 |
| 11 | `ollamaNeedsKey` is a whole-URL substring test (`Ollama.hs:101`) → a host containing `ollama.com` is treated as cloud | Security 1, PM Q1 | IN SCOPE | §4.2 — exact host via `hostKindFor` |
| 12 | `provider_type` invalid/`""` has no fail-closed outcome for the `Bool` sites (configured, auth, readiness guard) | Security 4, CTO 9, CTO 14 | IN SCOPE | §2.2 table, §2.3 |
| 13 | `kindLabel` / `kindOf` named but do not exist | CTO 9 | IN SCOPE | §2.2 names the real functions |
| 14 | `resolveDefaultModelForName` swallows the `Left` | Security 3 | IN SCOPE | §2.4 |
| 15 | Vault-key injectivity only holds for grammar-valid names; state that the grammar runs first | Security 5 | IN SCOPE | §2.5 |
| 16 | `default_model` seeding contradicts `handleProviderCreate`'s `seedCfg` (`API.hs:5611-5615`) | CTO 12 | IN SCOPE | §6.1 names the bypassed step |
| 17 | Done-when 8 collides with the out-of-scope normalizer bug | PM B4, CTO S11 | IN SCOPE | §10 test 20 states the layout |
| 18 | Tests 5 and 8 assert something a `SomeProvider` (existential) cannot observe | CTO 10 | IN SCOPE | §10 — observable assertions |
| 19 | Test 20's fixture file does not exist | CTO 11 | IN SCOPE | §10 — built inline |
| 20 | §12's audit grepped `"ollama"` and missed the `"openai-compatible"` literals | CTO 7 | IN SCOPE | §12 audit rewritten |
| 21 | Uncovered Done-when items: `/test` reads `/api/tags`; "can be made Default"; "address editable" | CTO 15 | IN SCOPE | §10 tests 16b, 19b, 19c |
| 22 | Work-unit order is implicit | CTO 16 | IN SCOPE | §13 |
| 23 | Channels `kind` precedent not cited | CTO 8 | IN SCOPE | §2.1 |
| 24 | `Registry.hs:433` mislabelled in the risk table | CTO 13 | IN SCOPE | §12 |
| 25 | `TEST_FAILURES` has no cause for the two new error states | Designer 5 | IN SCOPE | §8 |
| 26 | A hand-edited instance with no `base_url` renders no badge | PM S6 | IN SCOPE | §8 — stated |
| 27 | The SSRF floor runs only in the probe, not on the chat/`/test` path | Security 2 | PRE-EXISTING | One line in §12; not this change's to close |
| 28 | Probe cache grows as instances come and go | own | IN SCOPE | §12, already recorded |

## Questions answered

- **PM Q1** (`ollamaNeedsKey` on an instance) — answered by #11: the instance
  path uses exact host equality, so a hostname merely containing `ollama.com`
  is an ordinary daemon.
- **PM Q2** (is Done-when 8 meant to force the normalizer fix?) — no. The
  normalizer bug is explicitly out of scope in the requirements; test 20 states
  the layout it uses so the item is demonstrable without it (#17).

## Counts

| Bucket | Count |
|---|---|
| IN SCOPE — design defect | 26 |
| PRE-EXISTING | 1 (#27) |
| CONSTRAINT CORRECTION | 0 |
| NEW REQUIREMENT | 0 |

No reviewer reopened a frozen requirement; no finding would change
user-facing behaviour.

---

# Round 2 triage

| Reviewer | Verdict | Blockers |
|---|---|---|
| Product Manager | **APPROVED** | 0 (5 suggestions) |
| Architect | NEEDS_REVISION | 2 |
| Designer | NEEDS_REVISION | 2 |
| CTO | timeout | — |
| Security Design | timeout | — |

All round-1 blockers were confirmed closed by the reviewers that returned.
Both round-2 blockers were introduced by the round-2 revision itself.

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | §5.1 keyed the cache by URL, deleting the state that distinguishes "address changed" from "never probed" — breaks the synchronous answer `OllamaReadinessProbeSpec.hs:216-233` asserts | Architect 1 | IN SCOPE | §5.1 — entries keyed by NAME, `csProbedUrl` kept |
| 2 | §5.2's "Ollama-kind with no `base_url` → RdPending" also caught the built-in, dropping the local badge on a fresh install (`rcProviders = Map.empty`) and breaking `:263-270` | Architect 2 | IN SCOPE | §5.2 — the built-in keeps `defaultOllamaBaseUrl` |
| 3 | §7's "widen `custom`" contradicts the two hint strings it quotes (`custom` drives four strings) | Designer 1 | IN SCOPE | §7.2 — a per-kind `COPY` table |
| 4 | §7 said nothing about `ProviderEditor.tsx:104/:106`, which still shows `…/v1` and "server" for an instance | Designer 2 | IN SCOPE | §7.3 — added |
| 5 | §8 said `provider-unresolved` has no sentence; it does (`providers.ts:64`) | Designer 3a | IN SCOPE | §8 rewritten |
| 6 | §8 said a bad `provider_type` shows "no badge"; `kindLabel` → `openai-compatible` made it a configured row with `No key saved` | Designer 3b, PM 4 | IN SCOPE | `kindLabel` → `"unknown"`; §8 rewritten |
| 7 | An instance's address can be cleared in the editor and Save is a silent no-op (`changeProblem` checks only a non-empty address) | Designer 4 | IN SCOPE | §7.1 — `changeProblem` refuses it |
| 8 | The requirements' mock shows the calm Address hint; `addressWarning` fires for `http://arrakis.local:11434` | Designer 5 | IN SCOPE | §7.2 — noted for acceptance |
| 9 | `API.hs:5639` (create) and `:5757` (update) also call `adOllamaReadiness`, not named in §9/WU4 | Architect 3 | IN SCOPE | §5.3 — five sites in a table |
| 10 | `resolveDefaultModelForName` has six callers, not five | Architect 4 | IN SCOPE | §2.4 |
| 11 | Stale invariant comments assert the global cap (`OllamaReadinessProbe.hs:19-23`, spec `:101,179`) | Architect 5 | IN SCOPE | §5.1, §9, WU3 |
| 12 | No test asserts the frontend sends the typed address verbatim (no `/v1`) | PM 2 | IN SCOPE | §10 test 22b |
| 13 | The Address helper line is pre-existing and unchanged | PM 1 | IN SCOPE | §7.2 |
| 14 | Constraint 2's reading (two names on one URL) should be raised to the operator | PM 3 | IN SCOPE | §5.1 — now per-name, so no exception is needed |
| 15 | §8's two new error sentences are not frozen contract | PM 5 | IN SCOPE | §8 — stated |

## Round 2 counts

| Bucket | Count |
|---|---|
| IN SCOPE — design defect | 15 |
| PRE-EXISTING | 0 |
| CONSTRAINT CORRECTION | 0 |
| NEW REQUIREMENT | 0 |

CTO and Security Design timed out in round 2 (600 s); both are re-run against
round 3 with narrower prompts.

---

# Round 3 triage

| Reviewer | Verdict | Findings |
|---|---|---|
| Architect | **APPROVED** | 2 suggestions |
| CTO | **APPROVED** | 3 suggestions |
| Security Design | **APPROVED** | 2 suggestions |
| Product Manager | NEEDS_REVISION | 2 blockers, 1 suggestion |
| Designer | NEEDS_REVISION | 1 blocker, 2 suggestions |

Round-2 blockers were confirmed closed by all three returning reviewers
(Architect verified §5.1's per-name cache restores the synchronous
address-changed answer and §5.2 keeps the fresh-install badge; Security
confirmed `hostKindFor` is exact-host so the round-1 key-exfiltration path is
closed).

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | `providerMeta` says "on this machine" for `not-running`/`not-installed` | PM B1, Designer B1 | **CONSTRAINT CORRECTION** | not reachable for a remote instance — `RdNotRunning`/`RdNotInstalled` are loopback-only (`OllamaReadiness.hs:133-135`; `OhOtherHost` → `RdUnknown`). Recorded in §7.3 so it is not re-litigated |
| 2 | §12 risk row and test 12 still say "keyed per URL" | PM B2, CTO 1, Architect 2 | IN SCOPE | fixed — both now say per-NAME |
| 3 | `changeProblem` tightening touches the generic kind (Constraint 6) | PM 3 | IN SCOPE | §7.1 — stated as a correction, with the reason |
| 4 | §5.1's guard written `csProbedUrl[name] /= Just currentUrl` also matches `Nothing` | Architect 1 | IN SCOPE | fixed — `Just probed <- lookup …` shape |
| 5 | §7.2's table claimed an Ollama model hint the `COPY` record does not have | Designer 3 | IN SCOPE | fixed — the instance has no `modelHint` |
| 6 | TTL refresh in flight for a name refuses the synchronous address-changed probe | CTO 2 | IN SCOPE | §5.1 — in-flight key is `(name, url)` |
| 7 | `ProviderConfig` count is 21 (6 positional, 15 record), not 27 | CTO 3 | IN SCOPE | §9 corrected; line numbers were already right |
| 8 | §2.5's vault-key invariant is not enforced by `instanceKind`'s raw `Map.lookup` | Security 1 | IN SCOPE | §2.2 — `instanceKind` refuses a section key failing `validateProviderName`; test 8b |
| 9 | `oprRefresh` fans out N concurrent probes with no ceiling after the per-key change | Security 2 | IN SCOPE | §5.1 — global ceiling of 4 alongside per-key slots |
| 10 | `ProviderEditor.tsx:91` says "Ollama on this machine needs no key." for an instance | own (found verifying #1) | IN SCOPE | §7.3, test 23b |

## Round 3 counts

| Bucket | Count |
|---|---|
| IN SCOPE — design defect | 9 |
| CONSTRAINT CORRECTION | 1 (#1) |
| PRE-EXISTING | 0 |
| NEW REQUIREMENT | 0 |

Round 4 re-runs the two reviewers that returned NEEDS_REVISION against the
revised text.

---

# Round 4 triage

| Reviewer | Verdict | Findings |
|---|---|---|
| Product Manager | **APPROVED** | 1 suggestion |
| Designer | NEEDS_REVISION | 1 blocker, 1 suggestion |

| # | Finding | Reviewer | Bucket | Action |
|---|---|---|---|---|
| 1 | The whole `keyless` branch is wrong for an instance, not just `:91`: `:131` labels its only destructive button `Reset to defaults`, `:52` calls `page.reset` (leaving the selection dangling), `:136` says "uses Ollama on this machine with its own default model again" | Designer B1 | IN SCOPE | §7.3 — all six `keyless` branches (`:52,58,121,131,133,136`) re-predicated on `p.name === 'ollama'` |
| 2 | The `:91` fix is only correctly scoped if the predicate is `p.name === 'ollama'` (an instance also has `p.type === 'ollama'`) | Designer S2 | IN SCOPE | §7.3 — the predicate is stated once, at the top |
| 3 | Nothing pins the widened `changeProblem` rule for the generic kind | PM S1 | IN SCOPE | §10 test 22c asserts both kinds |

## Round 4 counts

| Bucket | Count |
|---|---|
| IN SCOPE — design defect | 3 |
| CONSTRAINT CORRECTION | 0 |
| PRE-EXISTING | 0 |
| NEW REQUIREMENT | 0 |

Product Manager APPROVED round 4. Round 5 re-runs the Designer only.

---

# Round 5 — GATE PASSED

| Reviewer | Final verdict |
|---|---|
| Architect | **APPROVED** (round 3) |
| CTO | **APPROVED** (round 3) |
| Security Design | **APPROVED** (round 3) |
| Product Manager | **APPROVED** (round 4) |
| Designer | **APPROVED** (round 5) |

Two Designer suggestions from round 5 were taken in the same commit:

| # | Finding | Bucket | Action |
|---|---|---|---|
| 1 | `:104` cited for the placeholder pick; it is `:103` (`:104` is the `onChange` half of the same element) | IN SCOPE | corrected |
| 2 | `:125` passes `keyless={p.auth === 'keyless'}` to `ProviderTestResult` and is **correct** for an instance — "all six" invites a sweep that would break it | IN SCOPE | `:125` named as the seventh `keyless` use that stays; test 23d guards it |

## Gate summary

| Round | Reviewers returning | Blockers | Constraint corrections | New requirements | Pre-existing |
|---|---|---|---|---|---|
| 1 | PM, CTO, Designer, Architect, Security | 18 (merged 26) | 0 | 0 | 1 |
| 2 | PM, Architect, Designer | 4 | 0 | 0 | 0 |
| 3 | Architect, CTO, Security, PM, Designer | 3 | 1 | 0 | 0 |
| 4 | PM, Designer | 1 | 0 | 0 | 0 |
| 5 | Designer | 0 | 0 | 0 | 0 |

**All five reviewers APPROVED.** No finding reopened a frozen requirement and
none would change user-facing behaviour. One finding was a constraint
correction (a reachability argument, round 3). One pre-existing defect was
recorded and left out of scope (the SSRF floor runs only in the probe).
