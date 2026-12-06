# Project Context (Maintained by Orchestrator)

## Tooling
- Build/test/lint: `make check` (build + test + lint + frontend unit tests + frontend lint)
- **PR gate additionally requires** `make coverage` (gated frontend coverage; NOT part of `make check`)
- Everything runs inside `nix develop`; the Makefile wraps it. No GHC/cabal installed directly.
- SIGPIPE pitfall: redirect Haskell output to a file, then read it. Never pipe through `head`.

## Completed Work Units
| WU | Title | Key Files | Services Created |
|----|-------|-----------|-----------------|
| — | (none yet) | — | — |

## Established Patterns
- The warning sentence is produced **once, server-side**, and fanned out — never rendered per surface.
- `renderContextWarning :: ContextWarning -> Text` over three `Int`s: a prompt/path/key is structurally unrepresentable.
- The once-per-session mark is an STM claim in `StreamBroker` (one transaction, check+insert).
- A malformed `[context]` is detected by an **AST-level probe**, not `dioptional` (which demotes type errors to "absent").
- Insertion in the turn-end bracket: after `broadcastReplyDelivered`, **before** `tdOnTurnEnd`.

## Active Services
See SERVICE-INVENTORY.md (none added by this feature).
