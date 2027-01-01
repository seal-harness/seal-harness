# Static site preview port — Design Review Gate (APPROVED)

**Design**: `docs/superpowers/specs/2027-01-01-site-preview-port-design.md` (rev 8)
**Requirements**: `docs/superpowers/requirements/2027-01-01-site-preview-port-requirements.md` (frozen, amended 2027-01-01)
**Branch**: `feat/site-preview-port` (to create)

**Verdict: APPROVED — all five reviewers.**

| Round | Architect | Security | Product | Designer | CTO |
|---|---|---|---|---|---|
| 1 | timeout → findings read from transcript | timeout → findings read | timeout → findings read | timeout → findings read | timeout → findings read |
| 2 | CHANGES | CHANGES | CHANGES (1st attempt crashed: infra) | CHANGES | CHANGES |
| 3 | CHANGES | CHANGES | CHANGES | CHANGES | CHANGES |
| 4 | CHANGES | CHANGES | CHANGES | CHANGES | CHANGES |
| 5 (confirm) | APPROVE (after 1-line rule-4 fix) | APPROVE (2nd attempt after infra crash) | APPROVE | CHANGES → APPROVE (template fix) | APPROVE |

## What the rounds changed

**Round 1→3** (triage in the design's §0): the outcome type (`PreviewBind`,
`PreviewBindError`, `BindFailClass`), the `isAlreadyInUseError` discrimination,
`runPreviewOrigin` taking a `SealLogger` and logging its own failures, the export
lists, every record/arity site (including two positional constructors), the e2e
port stride, the TDD unit order, and the citation corrections.

**Round 2→3 constraint restoration.** A round-1 "harden" (no fallback on a
default-port bind failure other than in-use) was a narrowing the frozen
requirements do not allow; it was reversed: **the default (`port + 1`) falls back
on any bind failure; only an explicitly set `preview_port` is pinned.**

**Round 2→3 security blocker.** The fallback's OS-chosen port was never checked
against the gateway's port, and the preview fork runs before `runGateway` binds
(`Serve.hs:1069-1074` vs `:1077`) — a taken `port + 1` could have handed the
preview listener the gateway's own port and killed the gateway at boot. Closed
by `avoid = gcPort`: `bindPreviewSocket` is total on `pbPort /= avoid`, with a
bounded retry on the `0` entry (`PreviewAvoided`).

**Round 3→4**: an injected `BindAttempt` seam (so the fallback arm is tested
deterministically), `PreviewAvoided`, `BindFailClass` replacing `IOException`,
per-class phrase/fix, a presence check in `decodeSecurityConfig`.

**Operator decisions recorded during the gate:**
1. **Unparsable `preview_port` is a boot refusal** (not a silent default), both in
   `security.toml` and in a legacy `config.toml` `[gateway]` table. Requirements
   amended (Behaviour bullet + Done-when 9). Measured: `Toml.dioptional` demotes
   `"8444"`, `8444.5` and a failing `Toml.validate` to `Nothing`, so the check is
   a presence walk in `decodeSecurityConfig` (the `untrusted_execution`
   precedent), and a post-migration check in `Serve.hs`.
2. **`seal access-control configure` neither refuses nor warns** about an equal
   pair (new user-facing behaviour; declined — the boot refusal is the gate).

## Pre-existing issues to file with the PR

- `Migrate.hs`'s `gatewayKeys` omits four keys the codec reads
  (`file_explorer_enabled`, the three `file_download_*`), so a legacy
  `config.toml` entry for them is dropped by the migration.
- `SitePreviewOrigin.hs:143-146`'s `socketPort` matches only `SockAddrInet`, so an
  IPv6 `host` (`::1`, `::`) fails the bind with a pattern-match error.

## Gate process notes

- Sub-agents hit the 600 s provider timeout on the first pass; their working
  transcripts were read and their findings folded in as round 1.
- Two sub-agent attempts crashed on an infrastructure error
  (`~/.seal/keys/machines/askpass: resource busy`) and were re-spawned.
- One reviewer created a second clone under the workdir (`sh/`) and then could
  not find the uncommitted design doc in it; the re-confirm read the absolute
  path in the real clone. `sh/` was removed.
