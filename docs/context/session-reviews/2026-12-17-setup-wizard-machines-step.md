# Session review — setup wizard machine step + one-time local-execution record (WU-0…WU-7)

**Date:** 2026-12-17
**Scope:** the optional fifth wizard step (machines), the write-once
`local_execution_recorded` choice, `POST /api/setup/local-execution`, the
`adSecurityConfig` ref, the machine page and 5-step rail/eyebrow/bar.
Design gate PASSED 5/5 after four rounds; plan gate PASSED 3/3 after three.

## Summary

14 commits on `feat/setup-machines-step`. `make check` green (6788 Haskell
examples, hlint No hints, 1533 frontend tests, oxlint 0 errors); `make
hardened` links and its suite is green (6728 / 0); e2e 43 + 01 pass.

## Findings

### LOCAL-1 — A derived "setup complete" fact is not a one-time gate (high)
The design's first cut used `ssRequiredComplete` as the "the wizard is over"
gate. It is already `True` before step 5 is reachable (the repository step is
`required: false`) and it can *un*-complete (deleting the default provider). The
route would have 409'd from the first call. **Repair:** the record is its own
write-once marker (`[untrusted_execution] local_execution_recorded = true`),
written with the value in one `security.toml` write; the route refuses when it
is set. State-level, not derived.

### LOCAL-2 — A file-authority ref is the wrong shape for a live choice (high)
`adSecurityConfig` was a boot-time value. The first fix made it a per-use
*file read*, which would have made a hand edit live mid-session (contradicting
"edit + restart"). **Repair:** `IO (Either Text SecurityConfig)` over an
`IORef` seeded at boot and written only after the one record succeeds;
fail-closed on `Left` (`unreadableSecurityConfig` refuses local execution).

### LOCAL-3 — A "reached" criterion must be the fact a test wrote (high)
`recordDiscoveredOs` records `mfcOs` only for a *saved* machine (`unless
unsaved`), so a machine added from the wizard's unsaved form had no `mfcOs`:
"Only on the machines you add" stayed disabled and the route 422'd forever.
**Repair:** `reachedMachines` = `MtSsh` + `mfcOs` only, and the wizard re-tests
the saved machine (`POST /api/machines/:name/test` with no body) after create.

### LOCAL-4 — A migration that re-derives a flag will undo a one-time record (medium)
`Migrate.stripRetiredSection` rebuilds `[untrusted_execution]` from the retired
`mode`. That would drop the marker and flip `allow_localhost`. **Repair:**
`recordedChoice` carries the recorded value and marker through both branches and
still strips the old block.

### LOCAL-5 — A hardened build must be run, not assumed (medium)
`make hardened` did not compile on `main` (#472 `_paths` vs `paths`), and its
test suite had two more `-Werror` breaks (helpers outside the CPP guard; an
import only redundant in that build). The new `hardenBuild` + `BuildSpec` can
only be verified there. **Repair:** fixed the pre-existing breaks in the same
PR; the setup tests now record the answer each build permits (a hardened build
refuses `allow_localhost = true`).

### LOCAL-6 — A UI extraction must re-check the exact callbacks it replaced (medium)
Moving the test-gating state to `useAddMachineForm` dropped
`setConfirmHostKey(undefined)` on a fresh host-key prompt: a stale confirmed
fingerprint could be re-sent. Caught by adversarial review, restored as
`askHostKey`. **Repair:** a hook that absorbs a page's state must absorb its
whole edit contract; the parity test covers the happy path, not that detail.

### LOCAL-7 — Clone behind `main` fails a lint fixed upstream (low)
A fresh install picked up the same oxlint version, but `main` had already
renamed a `children` prop (`e7b74d0`) that the clone predated. Rebasing on
`origin/main` cleared it. **Repair:** rebase before reading a red gate as yours.

## Process notes

- Round-after-round the gates caught real, cheap-to-fix defects; the four
  design rounds and three plan rounds were worth it. Keep the
  requirements-amendment habit: the operator changed decision 3 twice mid-design
  and each change was recorded before the code moved on.
- `make check` runs the oxlint gate; the 3 errors it showed were pre-existing on
  `main` — confirm against `origin/main` before fixing someone else's file.
