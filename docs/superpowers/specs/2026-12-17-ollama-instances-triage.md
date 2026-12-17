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
