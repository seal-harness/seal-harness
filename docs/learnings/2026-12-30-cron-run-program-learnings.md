# Learnings — a schedule that runs a program (PR #504)

## What the implementation found that the plan had missed

- **`[cron]` needs the same two-absence rule as `[untrusted_execution]`.** The
  plan said `Toml.dioptional (Toml.table cronConfigCodec "cron")` and stopped
  there. But `dioptional . table` decodes a table whose /contents/ fail as
  `Nothing` — indistinguishable from absent — so a malformed
  `allowed_programs = [1, 2]` would silently read as "nothing allowed" rather
  than a boot error. `decodeSecurityConfig` now carries the
  `sectionPresent "cron" … && isNothing (scCron cfg)` refusal, exactly like
  `untrusted_execution`. The `SecuritySpec` decode-failure case is what
  surfaced it.
- **A program schedule's `prompt` is optional, so the per-field prompt rules
  in `createJob`/`validateUpdate` cannot stay as they were.** Requiring
  1–4000 chars unconditionally refused every program-only create. The
  `createJob` guards are now `Nothing <- ncTask nj` (message schedules only,
  unchanged) and the whole-job `validateJob` is the authority for program
  messages ("if non-empty, 1–4000 and not `/`-leading"), exactly as the design
  put it.
- **A non-zero exit from `printf 'hello from the program'` is real, not a
  bug.** The first manual-run program printed `hello` and exited 1 — because
  `printf` treats the first word as a format string, and `hello` had no
  `%s`. The run was a correct `exited with status 1`. The second manual case
  used `printf '%s-hi'` to get a clean exit 0.
- **`cronFireDelegate`'s `now` is needed for `startProgram`, and the hardened
  build still has to compile the wiring it will never call.** Under
  `-f remote-only-untrusted` the program branch returns the refusal before
  `startProgram`, which made every program-path import unused
  (`-Werror=unused-imports`). The fix is not to CPP-gate the imports (hlint
  then splits them) but to keep the wiring in both builds and name
  `programRunnerDeps` in the hardened arm, so the hardening stays a compile-time
  fact instead of a deleted-import drift.
- **`uioProgramRun` takes an `UntrustedIO` handle first** (`uioProgramRun
  handle mSink spec`), not just `mSink spec` — the Serve wiring builds a local
  handle via `mkLocalUntrustedIO (WorkspaceRoot (spHome paths))`; the workspace
  root is ignored by the run (the cwd travels in the `ProgramSpec`).
- **The program-gate allow-list is one boot snapshot** (`cronAllowedPrograms`
  in `Serve.hs`), canonicalised like the runner canonicalises a candidate;
  a hand edit of `security.toml` needs a restart, as designed.
- **A `message_after` run needs a working provider to open the session.** With
  no vault key the OpenAI-compatible provider failed resolution and the run
  recorded `Turn failed — the model provider could not be resolved` (a correct
  `CrFailed`); the fake Ollama (`frontend/e2e/fake-ollama.ts`, keyless) was the
  way to prove the composed prompt reaches the session: the first user message
  was exactly `The scheduled program printed:\n\n-output\n\nTell me what
  happened.`

## Verified by running, not just by tests

- The manual run on a fresh `SEAL_HOME` with `[cron] allowed_programs =
  ["/usr/bin/printf", "/usr/bin/true", "/usr/bin/false"]`:
  - exit 0 → `completed`, `output: "-hi"`, sessions list stayed `[]` (no session);
  - exit 1 → `failed`, `error: "exited with status 1"`;
  - not allow-listed (`/usr/bin/env`) → `failed`, `error: "not allowed: /usr/bin/env"`,
    `output: null`;
  - `/usr/bin/true` → `completed`, `output: ""`, `output_chars: 0`, and the
    `Last output` row read `The last run printed nothing`;
  - `message_after` + `printf` → one session, first message = lead-in + output
    + written message, run `completed`;
  - `message_after` + `/usr/bin/true` → no session (`session_id: ""`), run
    `completed`;
  - the browser proved `Last output` refreshes without a reload (`Runs 0 → 2`,
    output `-from-ui`) via the `ChangedSchedules` broadcast, and the
    "Runs a program on a schedule" head line, the radiogroup, the four program
    fields and the box-conditional message fields all render.

## Environment

- Same macOS USB-drive gotchas as the previous PR: `find . -name '._*' -delete`
  before every cabal/playwright invocation; `SEAL_BIN=<list-bin path>` inside
  `nix develop` for e2e.
- Pre-existing failures on this branch, proved at the base commit:
  `Seal.Command.Model list shows a configured section default` (fails without
  this change), and under `-f remote-only-untrusted`
  `MachineRoutingSpec` "a session recorded on local runs on local" (that spec
  has no CPP gate and `mkLocalExec` fail-closes under the flag; untouched by
  this feature).
