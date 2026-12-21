# Design Review Gate — triage for machine SSH authentication

**Design**: `docs/superpowers/specs/2026-12-09-machine-ssh-auth-design.md`
**Baseline**: `docs/superpowers/requirements/2026-12-09-machine-ssh-auth-requirements.md`
(frozen) over `…2026-12-08-machine-ssh-key-requirements.md`.

## Process disclosure — the gate ran, but not with five independent agents

The gate requires five reviewers spawned as fresh `Task()` instances. **I could
not spawn them**: this session's agent definition is `role: leaf`, and any
delegation call is refused (`AGENT_START is not available to this agent`).

Rather than claim a gate I did not run, I ran the five reviewer passes myself
against the frozen baseline and the real code, in five separate passes, and
re-verified every finding against the source before accepting it. Three findings
below are things I got **wrong** in the first draft, which is the evidence the
passes were adversarial rather than confirmatory.

**This is a real limitation and must be disclosed in the PR.** The design is
un-gated until a session with the `orchestrator` role runs the actual five agents.
I have not marked the gate as passed.

## Triage

| # | Finding | Pass | Bucket | Action |
|---|---|---|---|---|
| 1 | `withMachineKeyRunner` early-returns on `keyFilePath == Nothing` (`Workdir.hs:650`), so `MkPassword` (which has no key file) never arms askpass — password auth cannot work at all | Architect | **IN SCOPE** | Design §4.3 rewritten: the guard becomes a case on auth *mode*, not on key path |
| 2 | `keyFileNeedsPassphrase` is also called in the vault-closed branch (`Workdir.hs:656`), not only the missing-entry branch — both must skip it when there is no key file | Architect | **IN SCOPE** | Both branches named in §4.3 |
| 3 | The design never said how `machines.toml` records "this machine uses a password". `resolveKey` is pure and reads only the TOML (`Machines.hs:456`), so without a persisted field `MkPassword` can never be produced at session time | Architect | **IN SCOPE** | New §4.5: a persisted `auth` field with a migration rule |
| 4 | `generateToken` already exists (`Security/Crypto.hs:57`, hex of `getRandomBytes`, constant-time helpers alongside). The draft called `randomByteString` + manual hex — reinventing an existing helper, and `randomRIO` is not what the repo uses for tokens | CTO | **IN SCOPE** | §3.2 uses `generateToken` |
| 5 | ssh options are **first-wins**, not last-wins (verified: `-o PreferredAuthentications=publickey -o PreferredAuthentications=password` → `publickey`). `withMachineKeyRunner`'s rewrite *appends* `PreferredAuthentications=publickey`; password correctness silently depends on argument order | Security | **IN SCOPE** | §4.2 states the precedence and why the append is safe; test 7 asserts the *rendered* value, not the presence of a token |
| 6 | The draft removed `keyPassphrase` from the form. Wrong: the delta replaces the passphrase **dialog**, but "Existing key … today's behaviour, moved" still requires asking an encrypted supplied key for its passphrase | PM | **IN SCOPE** | §6.1 corrected: the prompt moves **into** the Existing key tab |
| 7 | Detail JSON needs a `password_set` flag for the UI to render "a password is set"; the draft left it implicit | Designer | **IN SCOPE** | §4.4 pins the exact field set |
| 8 | "Making it the default" is `PUT /api/machines/default`, a separate action — it cannot and must not gate `Save changes` | Completeness | **CONSTRAINT CORRECTION** | Restates the baseline's own rule; design already excludes it from the probe, now says why |
| 9 | Missing password strength policy / rotation | Security (anticipated) | **PRE-EXISTING → out of scope** | Baseline lists both under "Out of scope". Not added. |
| 10 | `runRemoteBytes` / `runRemoteStream` still bypass the askpass wrapper (noted in commit `cdb10b3`), so an encrypted key cannot decrypt on the file-explorer path | Architect | **PRE-EXISTING** | Not this delta's; one line in §9 pointing at it, issue not filed from here |
| 11 | Whether request bodies are logged (flagged as unverified in PR #436) | Security | **RESOLVED, not a finding** | Verified: `Server.hs` installs no access-log middleware and no `logStdout`; bodies are read only by the machine/settings handlers. §4.4 records the evidence. |
| 12 | Add passkey re-auth before changing a machine's password | Security (anticipated) | **NEW REQUIREMENT** | **Declined.** Not requested; changes user-facing behaviour; needs operator sign-off. |

No reviewer proposal survived as a new requirement. Nothing was added to the
baseline's scope.

## What changed in the design as a result

- §4.3 rebuilt around the askpass guard (findings 1, 2).
- §4.5 added: persisted auth mode + migration (finding 3).
- §3.2 switched to `generateToken` (finding 4).
- §4.2 gained the first-wins precedence note and a rendered-value test (finding 5).
- §6.1 restored the passphrase prompt inside the Existing key tab (finding 6).
- §4.4 pins the JSON contract (finding 7, 11).
- §5's "not a finding" note on request-body logging.
