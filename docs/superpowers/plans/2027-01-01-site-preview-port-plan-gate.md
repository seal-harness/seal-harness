# Site preview port — Plan Review Gate (APPROVED)

**Plan**: `docs/superpowers/plans/2027-01-01-site-preview-port-plan.md` (rev 7)
**Design**: `docs/superpowers/specs/2027-01-01-site-preview-port-design.md` (rev 8, design gate APPROVED)
**Requirements**: `docs/superpowers/requirements/2027-01-01-site-preview-port-requirements.md` (frozen, amended 2027-01-01)

**Verdict: APPROVED — all three reviewers PASS (iteration 4 of the gate).**

| Round | Feasibility | Completeness | Scope & Alignment |
|---|---|---|---|
| 1 | FAIL | FAIL | FAIL |
| 2 | FAIL | FAIL | **PASS** |
| 3 | FAIL | **PASS** | **PASS** |
| 4 | **PASS** (3 one-line warnings) | **PASS** | **PASS** |

Each round used fresh reviewer instances (no cross-reviewer visibility), per the
plan-review-gate rules.

## What the rounds changed

- **Round 1 (rev 2–3).** Scope + Completeness: Done-when 6 had no plan item or
  test (two `AccessControlSpec` configure cases added); Done-when 4's
  "link absent" half unverified (a 503-on-mint case added); the legacy
  `config.toml` refusal had no testable anchor (an exported
  `legacyPreviewPortError` + shared `previewPortPresenceRefusal`); codec
  decode cases, a negative-value case, and a Rollback section added.
  Feasibility: the import list (`Katip (Severity (..), ls)` is needed, not just
  `Seal.Logging.Logger`) and the stale export-list citation — and its claim
  that `Toml.matchText`/`matchInteger`/`matchDouble` do not exist was
  **rebutted** by a measurement (`ghc -e ':t'`).
- **Round 2 (rev 4–5).** Completeness: the migration ordering chain stated
  (with `preview_port` in `gatewayKeys`, `gatewayTableSurvives` returns
  `False` for an unparsable value → nothing is moved → the post-migration
  check sees the table, a `MigrateSpec` case pins it); Done-when 2's "the link
  names that port" asserted on the fallback path; the `ServeWiringSpec`
  assertions name their helpers and needles. Feasibility: a **bare**
  `preview_port = 8444` decodes to `scGateway = Nothing`, so the `Just 8444`
  case is the `[gateway]` spelling; the refusal message derives the gateway
  port from the same document.
- **Round 3 (rev 6).** Feasibility: the `ServeWiringSpec` needles are
  argument-bearing (`previewPortConfigError gwCfgAccess`,
  `legacyPreviewPortError `) because `lineOf` scans import lines; the presence
  helper uses the in-tree value-carrying AST walk (`Config/File.hs:340-373`)
  instead of `tomlKeyPaths` (paths only); the remaining import edits named;
  `previewOriginAt cfg host (pbPort pb)`; `IOErrorType` has no `NoAddress`
  constructor (measured) so the class mapping is `UnsupportedOperation` only.
- **Round 4 (rev 7).** All PASS. Three one-line import warnings folded in
  (`Data.List.NonEmpty` + the `Security.hs` export list, `Serve.hs`'s
  `doesFileExist`, `ConfigSpec.hs`'s `defaultGatewayConfig`).

## Proportionality

Rounds 3–4 found no substantive defect — round 4 produced only three
one-line import edits and the round-3 fixes were needle-shape and
class-mapping details. The gate stopped at round 4 by the proportionality rule.
The Scope reviewer's two non-blocking warnings (the size of the typed-surface,
and a simpler `Either Text` alternative) are recorded in the plan's triage as
accepted: the extra types are what make the default-fallback arm testable
deterministically (design §0 r3 #1, #8).

## Process notes

- Sub-agent crashes on `~/.seal/keys/machines/askpass: resource busy` (an
  infrastructure error, not a review finding) were re-spawned each time.
- Reviewers read the uncommitted plan from disk (absolute path); one earlier
  design-gate reviewer had created a second clone and could not find an
  uncommitted doc there — the same mistake was avoided here by passing
  absolute paths.
