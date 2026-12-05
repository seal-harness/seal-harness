# Project Context — New-session field suggestions

Task-scoped (the repo's `docs/context/project-context.md` holds a previous
feature's committed context and is not touched by this work).

**Branch**: `web/new-session-suggestions` · **Issue**: #400 · **PR**: #401 (draft)
**Plan**: `docs/superpowers/plans/2026-12-04-new-session-suggestions-plan.md` (rev 3, gate-cleared)
**Design**: `docs/superpowers/specs/2026-12-04-new-session-suggestions-design.md` (rev 5)
**Requirements**: `docs/superpowers/requirements/2026-12-04-new-session-suggestions-requirements.md` (frozen, A1–A3)

## Tooling

- Haskell: GHC 9.12.4, GHC2021, `-Wall -Werror` + strict flags. **All through `nix develop`** via the Makefile: `make build`, `make test`, `make lint`, `make check`. Never install GHC/cabal/hlint.
- Focused Haskell test: `nix develop --command cabal test --test-options='--match "Decision"'`
- **SIGPIPE**: never pipe `cabal`/`hlint` through `head`/`tail`. Redirect to a log file, then read the log.
- Frontend: `npm --prefix frontend test` (vitest), lint via `npm --prefix frontend test` (oxlint runs in it). Deps pinned to exact versions.
- `frontend/dist` must exist when the Haskell library builds (`file-embed`).

## Repo rules that bite here

- The suggest route is a **plain gateway handler** (like `handleProviderTest`), not an opcode. No ISA registration. Untrusted-IO import bans do not apply, but `~/.seal` write access still must not be reachable from it.
- No partials (`head`/`fromJust`/`read`/`!!`), no `error`/`undefined` in production, `Text` not `String`, strict fields.
- Never `--no-verify`, never force-push. `git`/`gh` only through `BIN_EXEC` (credential injection).
- Never weaken or delete a test to make a change pass.
- `.cabal` and `test/Main.hs` are merge hotspots — minimal edits.

## Frontend app rules

- `frontend/src/core` (logic, plain TS, no React/browser globals — reach the browser/clock/network only through `core/ports.ts`), `frontend/src/ui` (views), `frontend/src/app` (boot).
- One way to the server: `core/api`. No polling (`setInterval` is a lint error).
- `src/styles/seal.css` is never edited; additions go in `src/styles/app.css`.
- No `innerHTML` / `dangerouslySetInnerHTML`.

## Completed work units

| WU | Title | Key files | Status |
| --- | --- | --- | --- |
| — | (none yet) | — | — |

## Established patterns

- **Provider key discipline**: `withApiKey key (k . headers . Just)` — the key lives only inside one continuation, never in a record (`Ollama.hs:613-617`).
- **Per-request timeout**: set `responseTimeout = responseTimeoutMicro n` on the `Request`, never on the shared manager (`Ollama.hs:406`).
- **New config table**: `Maybe XConfig` + `Toml.dioptional (Toml.table …)` + all-`Maybe` fields (`Config/File.hs:115-117, 276-282, 496-498, 597`).
- **New gateway route**: `Route*` ctor + `routeMeta` arm + `allRoutes` entry + `openApiMeta` arm in a *different* file (`OpenApi.hs:79`) + `expectedRouteCount` bump in `ApiRouteSpec.hs:17` + a `dispatchApi` arm **before** the `["api","sessions",sid,…]` captures.
