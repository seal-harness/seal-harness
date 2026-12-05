# Project Context (Maintained by Orchestrator)

## Tooling
- Build/test gate: `make check` (cabal build + test + hlint + frontend lint + vitest core/ui/old)
- Coverage gate: `make coverage` (BLOCKING; `.coverage-thresholds.json`, `frontend-core` 90% lines)
- Browser tests: `npm run test:browser` (CI only, NOT in `make check`)
- E2E: `make e2e` (CI-gated)
- Visual: `npm run test:visual` + `git diff --exit-code -- frontend/e2e/visual/differences.md`
- Haskell: GHC 9.12, GHC2021, `-Wall -Werror`
- Frontend: React 19 + TS + Vite; logic in `frontend/src/core`, views in `frontend/src/ui`

## Completed Work Units
| WU | Title | Key Files | Services Created |
|----|-------|-----------|-----------------|
| — | (none yet) | — | — |

## Established Patterns
- New Haskell module ⇒ three wiring places: cabal `exposed-modules`, cabal test
  `other-modules`, `test/Main.hs` (import + `spec` entry).
- New frontend logic goes in `core/`, never `ui/`; no browser globals in core;
  reach the outside only through `Ports`.
- Route adds need FIVE edits: Route.hs GADT + routeMeta + allRoutes, OpenApi.hs,
  API.hs `dispatchApi` — the runtime does not use the typed table.
- `core/wire/stream.ts`'s `decodeLists` rebuilds the frame from an EXPLICIT key
  list; any new wire field must be added there or the WS path silently drops it.
- `SessionStatus` in `core/sessions/status.ts` is the RUN state; the parking
  vocabulary is `ParkingStatus` in `core/sessions/parking.ts`.
- `.seal` is on an inner div (`AppShell.tsx:24`); portals must land inside it.

## Active Services
See SERVICE-INVENTORY.md (not applicable: no new services in this change).
