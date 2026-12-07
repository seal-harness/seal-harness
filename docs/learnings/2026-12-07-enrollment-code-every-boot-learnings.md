# Learnings: an enrollment code at every boot (issue #417)

**Captured**: 2026-12-07 (post-implementation, pre-PR self-reflect)
**Issue**: #417 — `fix(gateway): print a fresh enrollment code on every boot while nothing is enrolled`
**Branch**: `fix/enrollment-code-every-boot-417`
**Design amended**: `docs/superpowers/specs/2026-10-31-passkey-enrollment-grants-design.md` §7.3, §16.9

Durable facts about the enrollment-grant path that future agents should not have
to rediscover.

---

## 1. A grant's plaintext token is unrecoverable by design — only the digest is stored

`Grant.grTokenSha` holds `tokenDigest token` (SHA-256), never the token
(`EnrollmentGrant.hs`). So "the banner could just print the existing token" is
not an option: there is nothing to print. Any behaviour that needs a *visible*
code must mint a new grant. This is the fact that decides the whole shape of
this change — the alternative fix (re-print the outstanding token) is
impossible, not merely unchosen.

## 2. `bpMintGrant = Just CliToken` is the decision to mint; the *preserve* logic is in the handle

`BootPlan.bpMintGrant` (`Config/BootPlan.hs`, `mintFor`) already returns
`Just CliToken` whenever nothing is enrolled. The reason a restart went silent
was downstream, in `newAccessControlHandle` (`Gateway/AccessControl.hs`): it
loads any outstanding grant and preserves it if live, *before* consulting the
credential map. Changing the boot plan would not have fixed this. Confirm which
layer owns a decision before editing it — here the two layers disagree about what
"mint" means.

## 3. `make check` can exit 0 while a pipeline over its own log SIGPIPEs

`make check > log 2>&1; grep … log` reported `exit=0` and then the *grep*
died with SIGPIPE (exit 141) because one log line is enormous (the suite prints a
redacted provider request containing the whole system prompt). The gate had
passed; the reporting command had not. Read the log with `grep -c`/`tail`, never
a pipeline that can be cut off mid-stream, and treat the pipeline's exit code as
separate from the command it wraps.

## 4. `script -q /dev/null` cannot demonstrate TTY behaviour here

`script` on this macOS attaches a pty but the child's stderr did not reach the
capture file, so a TTY-only banner looked empty. A small `pty.fork()` helper
(read the master fd until a deadline, then `kill`) is what actually shows the
console text — e.g. `Open  http://localhost:8080/#enroll=<token>`. When a
behaviour is defined by "is stderr a terminal", verify it through a real pty, or
say you did not.

## 5. Off a TTY the code is a file, not log text — and it is rewritten each boot

`printAccessControlBannerTo` writes the token to `state/enrollment-token`
(mode 0600) and logs only the path when stderr is not a terminal, because stderr
under systemd/launchd is a durable log. Verified: three consecutive boots with
stderr redirected produced three different 64-hex tokens in that file. The
"always print the code" reading of any future request must not silently drop this
— a live credential in a log file is the thing the branch exists to avoid.

## 6. Both test suites construct `BootPlan` values, and one banner test was
   coupled to the old preserve-always rule

`test/Seal/Gateway/AccessControlSpec.hs` drives boot through a real
`bootPlan` (via `bootHandle`), so it exercises the new rule. But the banner test
"reports a preserved grant's minted_via and remaining TTL" asserted preserve
with *nothing* enrolled — the exact state whose behaviour changed. It was moved
to `rp_mismatch` (credentials present, unusable here), which is now the only
state that still preserves. When a rule narrows, the tests that encoded the old
rule must move to a state where the rule still applies — not be deleted.

## 7. `nothingEnrolled` is `Map.null bpCreds`, not `credentialAvailability == NoCredentials`

Deliberate: the asked-for scope is "nothing registered at all". `UnusableOnly`
(credentials exist, all for a different rpId) keeps the preserve behaviour, so a
token the operator minted is not invalidated by a restart. If someone later
argues rp_mismatch should also refresh the code, that is a new decision with its
own rationale — `credentialAvailability` already exists and would make the
one-line change, which is exactly why the current choice is commented in place.
