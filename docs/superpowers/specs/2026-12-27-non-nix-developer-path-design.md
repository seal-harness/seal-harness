# Non-Nix developer path — Design

**Status**: rev 32 (2026-12-27) — awaiting Design Review Gate. Round 3/4: architect
(F1–F4, rev 4; G1–G2, rev 15; H1, rev 16), CTO (C1–C7, rev 5; **APPROVED**
rev 14), product (P1–P6, rev 6; R1–R8, rev 8; N1–N5, rev 9; D1–D2, rev 13;
E1–E4, rev 14; **APPROVED** rev 14), designer (D1–D13, rev 7; **APPROVED** rev 13),
security (S1–S12, rev 17; N1–N5, rev 18; F1–F5, rev 19; G1–G4, rev 20; H1–H5, rev 21; J1–J4, rev 22; K1–K3, rev 23; L1–L3, rev 24; M1–M2, rev 25; M3–M5, rev 26; M6–M7, rev 27; M8–M9, rev 28; M10, rev 29; M11–M12, rev 30; M13–M15, rev 31; M16–M19, rev 32 (plan-review gate round 6, feasibility)).
**Requirements** (frozen, operator-approved 2026-12-27):
`docs/superpowers/requirements/2026-12-27-non-nix-developer-path-requirements.md`
**Branch**: `feat/non-nix-developer-path`

## Revision log — rev 2 → rev 3 (architect round 2)

| # | Finding | Bucket | Fix in rev 3 |
|---|---|---|---|
| 1 | §5's snippet calls `spawnSync`, which `global-setup.ts:1` does not import (`import { execFileSync } from 'node:child_process'`); `tsc` never sees `e2e/` (`frontend/tsconfig.json:21` includes only `src`), and a textual pin on `IN_NIX_SHELL` would still pass — so nothing would catch it | IN SCOPE | §5 states the import change explicitly; §4 assertion 5 also asserts `spawnSync` is imported in that file |
| 2 | §8.3's GHC probe is `command -v ghc`, but the macOS GHC is keg-only (`ghc@9.12`), so a second run re-fires the install — idempotence broken for the most important tool | IN SCOPE | §8.3 GHC probe: `command -v ghc`, **or** `brew --prefix ghc@9.12` naming an existing `bin/ghc`; then the 9.12.x version check |
| 3 | A too-old GHC is tagged `[skip]` and then the GHCup step runs — the tag and the "skipped" count both lie | IN SCOPE | §8.4: an old `ghc` prints a `[note]` line ("found ghc 9.4.7 — too old (need 9.12)"); the step itself is `[ghcup]`, never `[skip]` |
| 4 | §8.4 prints `$HOME/.ghcup/bin` only when it is "not already on PATH", but the Ubuntu branch must put it on its own PATH to run `ghcup`/`cabal`/`ghc` in the same invocation — the line would never print | IN SCOPE | §8.4: the "already on PATH" test is against the PATH **snapshotted at start-up** (`PATH0`), and the printed PATH lines are computed from that snapshot |
| 5 | macOS gets hlint 3.11 (brew) while Ubuntu is pinned to 3.10 "the measured baseline" — the gate would mean different things on the two platforms | IN SCOPE | §8.3: same rule on both — the probe accepts only 3.10.x; wherever it is missing or a different version, `cabal install hlint-3.10` (Nix shell is 3.10: `hlint --version` → `HLint v3.10`) |
| 6 | §12 says "`PLAYWRIGHT_BROWSERS_PATH` is set in the shell"; the flake's export is gated off x86_64-darwin (`flake.nix:158-164`) | IN SCOPE | §12 risk row corrected: on x86_64-darwin the shell sets no browser path, so the preflight correctly reports missing browsers there |
| 7 | §8's "no dependency beyond curl…" vs the Ubuntu branch installing `curl` | IN SCOPE | §8: on Ubuntu the apt bootstrap step (`curl rsync openssh-client` + build deps) runs **first**, before the Node tarball or the GHCup bootstrap need `curl` |
| 8 | `BOOTSTRAP_HASKELL_MINIMAL=1` is load-bearing for *scope* (without it the bootstrap installs its own GHC and cabal and the script installs them again), not just `NONINTERACTIVE=1` for rc files | IN SCOPE | §8.3 note says both env vars are load-bearing and why |

## Revision log — rev 31 → rev 32 (plan-review gate round 6, feasibility)

One fix closes all four: §10 now carries **one** authoritative shim table (category,
behaviour, fixture), and the two drifted prose lists are deleted.

| # | Finding | Bucket | Fix in rev 32 |
|---|---|---|---|
| M16 | `agent-browser` is in no shim category — the `--with agent-browser` cases assert a logged `agent-browser install` that can never happen (127 under `set -euo pipefail`) | IN SCOPE | the table gains a **policy shim `agent-browser`** (logs argv, exits 0) |
| M17 | `uname` was a pass-through wrapper — it would exec the host's real `uname`, printing `Darwin` on the macOS verification machine, so no Ubuntu case selects the Linux branch | IN SCOPE | the table makes `uname` a **per-case fixture**: `-s` prints the case's platform (`Darwin` / `Linux`), `-m` prints the case's machine; each case states its fixture |
| M18 | `tar` was pass-through in the plan, log-only in the design, and the tarball fixture body was unspecified — a real `tar` over a non-archive body fails the Ubuntu e2e's `failed 0.` | IN SCOPE | the table makes `tar` a **stub** (logs argv, exits 0) and pins the tarball fixture body as arbitrary bytes (no real archive is unpacked) |
| M19 | the missing-`brew` darwin case is unreachable in the plan's step order: `$(brew --prefix ghc@9.12)` under `set -e` aborts 127 before the pinned `[fail] brew  not found — https://brew.sh` | IN SCOPE | §8.3: **`brew` presence is tested before the PATH prepend** — no `brew` → the pinned `[fail]` line, exit 1; and the ordinary darwin case's `brew --prefix ghc@9.12` output is stated (`/opt/homebrew/opt/ghc@9.12`) |

## Revision log — rev 30 → rev 31 (plan-review gate round 6)

| # | Finding | Bucket | Fix in rev 31 |
|---|---|---|---|
| M13 | macOS `$HOME/.local/bin` is residue of the dropped hlint pin: nothing installs there on macOS now (hlint is `brew install hlint`, cabal is `brew install cabal-install`), yet the PATH prepend and the printed export block still name it | IN SCOPE | §8.3 prepend: macOS is `"$(brew --prefix ghc@9.12)"/bin` only; §8.4 export bullets/samples drop the macOS `~/.local/bin` line. Ubuntu keeps `~/.local/bin` (the Node tarball's symlinks) |
| M14 | `[cabal]` is a dead tag once the hlint pin is gone (nothing produces it); the old-GHC case still says `[ghcup]`/`[cabal]` | IN SCOPE | the closed vocabulary drops `[cabal]`; the old-GHC case is `[brew] ghc@9.12` on macOS, `[ghcup] ghc` on Ubuntu; the Ubuntu sample's hlint line is `[apt] hlint  apt-get install -y hlint` |
| M15 | the skip-reason rationale cited `$HOME/.local/bin/hlint`, no longer an install target | IN SCOPE | reworded: false for the keg-only GHC (found through `brew --prefix`, not on `PATH`) |

## Revision log — rev 29 → rev 30 (plan-review gate round 4, continued)

| # | Finding | Bucket | Fix in rev 30 |
|---|---|---|---|
| M11 | The hlint 3.10 exact pin is not derivable from the frozen baseline (it asks for the same *commands*, not the same version) and its fallback state breaks "skips what is already installed" — operator decision 6 (2026-12-27): **drop the pin** | NEW REQUIREMENT → operator accepted the dropping | §8.3 hlint row: `brew install hlint` (macOS) / `apt-get install -y hlint` (Ubuntu); the probe is `command -v hlint`; any version is accepted and a `[note]` reports version skew vs the Nix shell's 3.10. Deleted: `cabal update` before hlint, `cabal install hlint-3.10`, the install-dir-first probe, the export-ordering comment, the hlint-failure `[fail]` text and its 3 sentences, the stateful hlint second-run case, the §11 compile paragraph |
| M12 | §10's hlint cases and §11/§12 text still describe the pin | IN SCOPE | §10: the hlint case is now "`command -v hlint` → `[skip]` found at <path>"; the wrong-version case becomes the `[note]` skew case; §11/§12 rewritten |

## Revision log — rev 28 → rev 29 (plan-review gate round 4)

| # | Finding | Bucket | Fix in rev 29 |
|---|---|---|---|
| M10 | §11's verification list has no passing run for `PLAYWRIGHT_BROWSERS_PATH` **unset** with browsers in the default cache — the one path decision 2 / Done-when 6 name; a wrong `cacheDir` would pass every listed run | IN SCOPE | §11 names the run: a temp `HOME` whose `Library/Caches/ms-playwright` (macOS) / `.cache/ms-playwright` (linux) holds the three browser folders from `browsers.json`, variable unset → exit 0. §10 also gains the missing-`apt-get` case (`[fail] apt-get  not found`, exit 1) and the unsupported-platform "shim log is empty" assertion |

## Revision log — rev 27 → rev 28 (plan-review gate round 2, continued)

| # | Finding | Bucket | Fix in rev 28 |
|---|---|---|---|
| M8 | §7 still specified the `mktemp -d` / `trap` rewrite of `setup-walkthrough.sh` while the plan (rev 2) declined it as outside the frozen baseline — the two documents disagreed | IN SCOPE | §7's "/tmp paths replaced" paragraph is **deleted**: the baseline asks only for the cabal-on-PATH change; the `/tmp` hardening is a separate issue. §7 shows the `$CABAL` change only (the `$WORK/...` path in the snippet goes back to the existing `/tmp/walk-server.log` — no, it keeps whatever the script has today: `/tmp/walk-server.log`) |
| M9 | §10 item 1 said `MakefileSpec` is "written first, RED against today's Makefile", but the plan put the spec in a later WU than the edits | IN SCOPE | §10 item 1: the pins are **written in the WU that makes the edit** — the Makefile assertions in the Makefile WU, the `global-setup.ts` pins in the `global-setup.ts` WU — each RED before the edit, GREEN after. The separate `MakefileSpec` wiring is part of that same WU |

## Revision log — rev 26 → rev 27 (plan-review gate round 2, continued)

| # | Finding | Bucket | Fix in rev 27 |
|---|---|---|---|
| M6 | `PLAYWRIGHT_BROWSERS_PATH=0` — the design's rule (`<playwright-core>/.local-browsers`) was replaced in the plan by "delegate"; there is nothing for a standalone script to delegate to | IN SCOPE | §6 re-states the `0` branch concretely: `join(dirname(require.resolve('playwright-core/package.json')), '.local-browsers')`, the same package the script already resolves for `browsers.json`; the plan's verify gets a fourth run for it |
| M7 | The `[fail]` text for a failed `cabal install hlint-3.10` (fallbacks, "`make lint` runs that version", "no need to re-run") is in §8.3 but was not carried into the plan's case list; and the plan's DoD grep could not match `CONTRIBUTING.md:185` ("do **not** install GHC") | IN SCOPE | §10's case list names the hlint-failure case (exit 1, the three sentences in the `[fail]` output); the docs DoD grep becomes `grep -in 'install GHC'` / `grep -in 'Everything runs through'` |

## Revision log — rev 25 → rev 26 (plan-review gate round 2)

| # | Finding | Bucket | Fix in rev 26 |
|---|---|---|---|
| M3 | Assertion 5's clause "and the file calls no other `node:child_process` function" is not implementable by a plain substring check — `spawn` is a prefix of `spawnSync`, `exec` of `execFileSync` | IN SCOPE | §4 assertion 5 is the two plain textual pins only: no `IN_NIX_SHELL`; the `node:child_process` import line names `spawnSync`. The clause is dropped |
| M4 | §10's sandbox description gives one category of shim (policy commands that log argv); the probe tools (`git`, `ghc`, `hlint`, `age`, `openssl`, `rg`, …) have no stub, so a "second run → all `[skip]`" case cannot pass | IN SCOPE | §10: **two categories** — policy shims that log argv (`brew`, `apt-get`, `sudo`, `ghcup`, `cabal`, `npm`, `env`, …) and **stub tools** that are "present" (exit 0, print a version) for every probed tool (`git`, `ghc`, `hlint`, `node`, `age`, `openssl`, `rg`, `tmux`, `jq`, `sqlite3`, `qrencode`, `gh`, `rsync`, `ssh`, `curl`); negative cases (old ghc, 3.11 hlint) are stubs that print the bad version |
| M5 | The Ubuntu e2e run cannot reach `failed 0.`: the `curl` shim emits nothing for `SHASUMS256.txt`, so the exact-match check finds zero lines | IN SCOPE | §10: the `curl` fixture is URL-aware — the `SHASUMS256.txt` URL prints one line `<hash>  <tarball file name>`, the tarball URL writes a body; the `sha256sum`/`shasum` shim prints the same `<hash>` |

## Revision log — rev 24 → rev 25 (plan-review gate)

| # | Finding | Bucket | Fix in rev 25 |
|---|---|---|---|
| M1 | The WU-6 shim set has no `env`, but the bootstrap line runs `env -i … curl … \| env -i … sh` — `env` is not a bash builtin, so it resolves by bare name through the sandbox `PATH`, which is the shim dir alone → command not found, the Ubuntu e2e case cannot pass | IN SCOPE | §10: the shim set gains `env` (and the script is audited for any other bare command: `dirname`, `head`, `chmod`) |
| M2 | `nodeImportCovers` (7 exports, whole-identifier matching, multi-line + namespace imports, ~5 unit cases) is more mechanism than decision 3 asks for; a direct textual pin on the import line catches the same one-line failure | IN SCOPE (simplify) | §4 assertion 5: a **direct textual pin** — the file imports `spawnSync` from `node:child_process` (and uses no other child_process function unimported: the pin checks the four names the file actually calls: `execFileSync`, `spawnSync`). The full-analyzer version is dropped. `frontend/e2e/` not being type-checked stays a PRE-EXISTING issue |

## Revision log — rev 23 → rev 24 (security round 8)

| # | Finding | Bucket | Fix in rev 24 |
|---|---|---|---|
| L1 | K3's pin "every line of the script containing `curl`" is a false RED on the script's own legitimate lines — the Ubuntu apt package list (`curl rsync openssh-client`) and the printed ollama hint (`curl -fsSL https://ollama.com/install.sh \| sh`) contain `curl` and correctly carry neither `env -i` nor `-q` | IN SCOPE | §10: the pin is scoped to lines that **invoke** `curl` — not a package name or a printed hint. The two exempt lines are named in the spec so the exemption is checkable |
| L2 | With the e2e sandbox's `id` → 0 the non-root `sudo apt-get` branch is executed by no behavioural case, and the "shim `apt-get` was logged" link to "the run exercises the apt lines" is unasserted | IN SCOPE (minor) | §10: the e2e run also asserts the shim `apt-get` log is non-empty (the apt step really ran) |
| L3 | The e2e run has no stated expected exit code or summary | IN SCOPE (minor) | §10: states it — exit 0 when no step failed (every step is shimmed to succeed except none), summary line `Installed N, skipped M, failed 0.` |

## Revision log — rev 22 → rev 23 (security round 7)

| # | Finding | Bucket | Fix in rev 23 |
|---|---|---|---|
| K1 | Rev 22's new sentence says "the run the hostile-env case **(below)** uses" — the case is **above** it | IN SCOPE (docs) | "above" |
| K2 | The non-`--print` Ubuntu run reaches the apt step, which calls `sudo` — but §10 asserts the shim `sudo` log is **empty after every sandboxed run**. Unrunnable as written | IN SCOPE | §10: the Ubuntu e2e sandbox's shim `id` reports **uid 0** (`id -u` → 0), so the script's "already root" branch runs `apt-get` directly and `sudo` is never invoked — the empty-sudo-log assertion holds unchanged, and the run exercises the apt lines |
| K3 | The `curl` pin reads as if it applied to every `curl` mention in the document | CONSTRAINT CORRECTION (minor) | §10: "every line **of the script** containing `curl` …" |

## Revision log — rev 21 → rev 22 (security round 6)

| # | Finding | Bucket | Fix in rev 22 |
|---|---|---|---|
| J1 | The hostile-env case (rev 21 H4) needs a **real** Ubuntu run (it asserts the bootstrap `sh` arrived and both Node curls ran) while §10's Ubuntu bullet says `--print` only | IN SCOPE | §10: the Ubuntu sandbox has **two** run modes — the `--print` plan run (asserts the lines) and **one non-`--print` end-to-end run** (the shim `sudo` exits 1, so the apt step fails and the remaining steps must still run per §8.3's "following steps still run") — and the hostile-env case is pinned to the second |
| J2 | Rev 21 H2 made three log rows stale (G3, F1, N2) — the same defect class H1/H5 closed | IN SCOPE (docs) | each annotated "superseded by rev 21 H2: the `sh` shim is a wrapper" |
| J3 | Status line said "H1–H4, rev 21" for a five-row round | IN SCOPE (docs) | now H1–H5, J1–J4 |
| J4 | The H4 case's "the textual pin (below)" points the wrong way (the pins are above), and "a second bare `curl` cannot slip through" is an overclaim | CONSTRAINT CORRECTION | "above" fixed; the pin is stated as: every line containing `curl` also contains `env -i` and `-q`, and the Node helper is the only `curl` in the Node step; the behavioural assertion is named as the real one |

## Revision log — rev 20 → rev 21 (security round 5)

| # | Finding | Bucket | Fix in rev 21 |
|---|---|---|---|
| H1 | The N1 log row still says "hermetic … no inherited variable at all" while §8.3/§8.5 were narrowed — the rev 20 fix row claimed N1 was reworded, which was false | IN SCOPE (docs) | the N1 row is annotated "narrowed by rev 20 G2: the caller's `PATH` is inherited; `env -i` strips variables only" |
| H2 | "a `sh` shim — a copy of `/bin/sh` that also logs its argv" is not constructible: a verbatim copy logs nothing | IN SCOPE | §10: the `sh` shim is a **wrapper** — `#!/bin/sh` by absolute path, append `"$*"` to the log, `exec /bin/sh "$@"` |
| H3 | "what cannot be reached is anything not named in the shim dir" overstates: PATH containment covers **bare-name** lookup only, an absolute path (`/usr/bin/curl`) still runs | IN SCOPE | §10: the sentence is scoped to bare-name resolution |
| H4 | The hostile-env case and the `-q` pin cover one `curl` call; the Node path makes **two** (tarball + `SHASUMS256.txt`) and GHCup is Ubuntu-only, so the case's platform is unstated | IN SCOPE | §10: the case runs on the **Ubuntu** sandbox and covers **both** Node curls (and the GHCup bootstrap); the Node fetch goes through a single `env -i … curl -q` helper so the textual pin matches it once and no second bare `curl` can slip through |
| H5 | The rev 19 F5 row still says S1/S2 "point forward to N1" (now stale) | PRE-EXISTING (bookkeeping) | annotated superseded |

## Revision log — rev 19 → rev 20 (security round 4)

| # | Finding | Bucket | Fix in rev 20 |
|---|---|---|---|
| G1 | F3 closed only the curlrc half: `curl` is **left of the `env -i` pipe**, so `https_proxy`/`HTTPS_PROXY`/`all_proxy` and `CURL_CA_BUNDLE`/`SSL_CERT_FILE`/`SSL_CERT_DIR` still redirect the fetch or substitute the trust store — and the GHCup bootstrap has no checksum, so arbitrary bytes reach `sh` as the user (the Node tarball's SHASUMS256 comes down the same substituted session) | IN SCOPE | **both curls run under `env -i` too**: `env -i PATH="$PATH" HOME="$HOME" curl -q --proto '=https' --tlsv1.2 -sSf <url> \| env -i PATH="$PATH" HOME="$HOME" BOOTSTRAP_HASKELL_NONINTERACTIVE=1 BOOTSTRAP_HASKELL_MINIMAL=1 sh`; the Node fetch the same shape. `-q` stays (env -i alone still reads `$HOME/.curlrc`). §10 pins the `env -i` on the curl textually and adds a sandboxed case that exports `https_proxy` and `SSL_CERT_FILE` and asserts the fetch runs without them |
| G2 | The F2 narrowing did not reach §8.5 ("strips the whole inherited environment") or the N1 log row ("no inherited variable at all"); §8.3 said "every inherited variable is gone … the caller's PATH is deliberately passed through" in one breath; and the consequence of passing PATH on is unstated | IN SCOPE | §8.5 and N1 reworded to the narrowed claim; §8.3's sentence rewritten; it now names the residual: the bootstrap resolves its own `curl`/`sh`/`tar`/`mkdir` from the developer's `PATH`, so a `PATH` with a writable or `.` entry is a hijack surface — the one thing `env -i` does not buy |
| G3 | Test design: the shim list is presented as complete but is not (`ln` needed for the Node symlinks; the two-field match needs no awk/cut/tr), the F1 justification "so the `curl \| sh` pipe cannot escape to a real shell" is wrong (the shim `sh` *is* a real shell — containment is from PATH), and it is unstated whether shim `sh` logs its argv | IN SCOPE | §10: shim set gains `ln`; states the two-field match uses `grep`/`sed` only; the `sh` shim is `/bin/sh` copied in and **logs its argv** so a case can assert the pipe was exercised; containment is stated as PATH-derived | **Superseded by rev 21 H2: the `sh` shim is a wrapper (log then `exec /bin/sh "$@"`) — not a copy or a symlink** || G4 | Two rev-19 log claims were false: the F5 row said S1/S2 point forward to N1 (they do not), and the F3 row said §8.5 names the hazard (it does not) | IN SCOPE (docs) | S1/S2 rows annotated "superseded by rev 18 N1 (`env -i`)"; §8.5 now names the curlrc/proxy/CA hazard (`-q` plus `env -i` on the curl) |

## Revision log — rev 18 → rev 19 (security round 3)

| # | Finding | Bucket | Fix in rev 19 |
|---|---|---|---|
| F1 | The shim-only PATH omits `mktemp`/`grep`/`sed`/`basename` the script itself needs, so the sandboxed cases are unrunnable as written | IN SCOPE | §10: the shim set is stated as **the policy commands plus the coreutils the script calls** — `mktemp`, `grep`, `sed`, `basename`, `mkdir`, `mv`, `rm`, `cat` — and the `sh` symlink points at the sandbox's own shell (`/bin/sh` copied in), so the `curl \| sh` pipe cannot escape to a real shell either | **Superseded by rev 21 H2: the `sh` shim is a wrapper (log then `exec /bin/sh "$@"`) — not a copy or a symlink** || F2 | `env -i PATH="$PATH"` reinstates the caller's PATH — "hermetic by construction" overstates | CONSTRAINT CORRECTION | the claim is narrowed: `env -i` strips every inherited **variable**; the caller's `PATH` is deliberately passed through (the bootstrap needs `curl`/`sh`/`tar`) and that is stated as the one inherited thing |
| F3 | `~/.curlrc` / `CURL_HOME` / `XDG_CONFIG_HOME` defeat both HTTPS fetches: `curl` sits left of the `env -i` pipe and reads the developer's config (a `proxy =` or `insecure` line), and `--proto`/`--tlsv1.2` do not defeat them | IN SCOPE | both curl invocations gain **`-q` as the first argument** (`curl -q --proto '=https' …`), which disables curlrc; §8.5 names the hazard. Applies to the GHCup bootstrap (§8.3) and the Node tarball (§8.3) |
| F4 | The N4 log row claims var-indirection coverage §10 does not provide | IN SCOPE (docs) | N4's row reworded: `tee -a` is pinned; var-indirection is not covered textually — the behavioural assertion is the gate |
| F5 | Status line still said rev 17 | IN SCOPE (docs) | fixed above; S1/S2 rows point forward to N1 for the `env -i` rule. **(Annotation later: the forward pointers landed in rev 20 G4, as "Superseded by rev 18 N1")** |

## Revision log — rev 17 → rev 18 (security round 2)

| # | Finding | Bucket | Fix in rev 18 |
|---|---|---|---|
| N1 | The rev 17 claim "no inherited `BOOTSTRAP_HASKELL_*` / `GHCUP_*` can redirect it" is unenforceable by a four-name deny-list (any other upstream switch sails through), and `GHCUP_USE_XDG_DIRS` was listed twice | IN SCOPE | the bootstrap becomes **hermetic**: `curl … \| env -i PATH="$PATH" HOME="$HOME" BOOTSTRAP_HASKELL_NONINTERACTIVE=1 BOOTSTRAP_HASKELL_MINIMAL=1 sh` — no inherited variable at all, so no deny-list to maintain. §8.3 and §8.5 state this; the claim is narrowed to what `env -i` guarantees. **Narrowed by rev 20 G2: the caller's `PATH` is inherited; `env -i` strips variables only** |
| N2 | The shim `PATH` tail "`/bin`, not `/usr/bin`" is a false containment premise on Ubuntu 24.04: `/bin` is a symlink to `/usr/bin` (merged-`/usr`) | IN SCOPE | §10: a `sh` symlink goes **in the shim directory** and `/bin` is dropped from `PATH` — the sandboxed `PATH` is the shim dir alone. Stated that on Ubuntu 24.04 `/bin` resolves to `/usr/bin`, so a `/bin` tail would be `/usr/bin` | **Superseded by rev 21 H2: the `sh` shim is a wrapper (log then `exec /bin/sh "$@"`) — not a copy or a symlink** || N3 | Assertion 2 forbids `nix` and `$(NIX)` on a recipe line but not `${NIX}` / `$NIX` / bare `NIX`, which make expands from the environment | IN SCOPE | §4 assertion 2 also rejects `${NIX}`, `$NIX` and `NIX` as a whole identifier on a non-exempt recipe line |
| N4 | The textual rc pin does not cover `tee -a` or a var-indirected target; it is only safe because the behavioural assertion is the real one | CONSTRAINT CORRECTION | §10 keeps that ordering explicit and adds `tee -a` to the textual pin's list; var-indirection is **not** covered textually — the behavioural check (no rc file in the temp `$HOME`) stays the gate |
| N5 | Bookkeeping: status line said "security (S1–S10)" while the log covered S1–S12; the rev 17 log said "the hash is in the commit message" — no commit can name itself | IN SCOPE | status line now S1–S12/N1–N4; the sentence says the commit is on the branch and the PR names it |

## Revision log — rev 16 → rev 17 (security round 1)

The security reviewer read the file mid-revision (header said rev 8 while a later
row cited rev 13) and asked for a frozen artefact. The requirements and this
design are committed on `feat/non-nix-developer-path`; the PR names the commit.

| # | Finding | Bucket | Fix in rev 17 |
|---|---|---|---|
| S1 | `BOOTSTRAP_HASKELL_ADJUST_BASHRC=1` inherited from the environment makes the GHCup bootstrap append to `~/.bashrc` (upstream `ask_bashrc` returns 1 → `adjust_bashrc` writes the profile) — breaking "never edits a shell rc file" | IN SCOPE | §8.3: the bootstrap runs under `env -u …` so no inherited `BOOTSTRAP_HASKELL_*` / `GHCUP_*` can redirect it; §10 pins it textually and asserts the temp `$HOME` has no rc file after a sandboxed run. **Superseded by rev 18 N1: `env -i` (no deny-list)** |
| S2 | `~/.ghcup` is not the only possible destination: `GHCUP_INSTALL_BASE_PREFIX` relocates the tree and `GHCUP_USE_XDG_DIRS` puts the binary in `$XDG_BIN_HOME` | IN SCOPE | §8.5: states the default (`~/.ghcup`) and that the strip is what guarantees it. **Superseded by rev 18 N1 (`env -i`)** |
| S3 | Node fetch: flags and checksum-line selection unstated; extraction into an existing dir | IN SCOPE | §8.3: `curl -fsSL --proto '=https' --tlsv1.2`, the `SHASUMS256.txt` line is an exact two-field match on `<tarball-name>` and must match exactly one line before comparing; extracted into a fresh `mktemp -d`, then moved in |
| S4 | `--with nope` on Ubuntu could be rejected *after* the root `apt-get update` step | IN SCOPE | §8.1: `--with` is validated **before** platform detection and before any step — an unknown name exits 1 with an empty step log on both paths; stated as the first thing main does. §10 adds the Ubuntu `--with nope` case asserting the shim log is empty |
| S5 | "nothing derived from the command line or the environment reaches an argv" is literally false (`$HOME` reaches `--installdir`, `SEAL_SETUP_OS_RELEASE` selects the os-release file) | CONSTRAINT CORRECTION | §8.5 reworded: no environment or command-line value reaches **`sudo`'s** argv; the package list is literal text in the script |
| S6 | `SEAL_SETUP_OS_RELEASE` is a test seam in a shipped script; sourcing is unsafe | IN SCOPE | §8.2: parsed with `sed`/`grep` and quote-stripped, never `source`d; §8.1 header says it is for the test suite |
| S7 | Shim PATH includes `/usr/bin:/bin` → real `sudo`, `curl`, `tar`, `shasum` are reachable; `sudo` is not in the shim list at all | IN SCOPE | §10: the shim set gains `sudo` (logs and exits 1 unconditionally, even in `--print`), `tar`, `shasum`, `sha256sum`; the fixed tail is `/bin` only (enough for `sh`), not `/usr/bin`; a case asserts the shim `sudo` log is empty for every sandboxed run |
| S8 | Textual rc pin passes on `>` (single), `sed -i`, `tee -a`, or an indirection | IN SCOPE | §10: the pin rejects `>` **or** `>>` **or** `sed -i` with a rc file name, and the behavioural assertion (temp `$HOME` has no rc file) is the real one |
| S9 | Makefile assertion 3 (NIX at column 0) passes on an indented re-add; assertion 2 (lowercase `nix` in recipes) passes on `$(NIX)` | IN SCOPE | §4: assertion 3 rejects `NIX` **anywhere on a non-recipe line** before an assignment operator, and assertion 2 also rejects `$(NIX)` on any recipe line; one unit case each |
| S10 | `nodeImportCovers` unstated for multi-line imports and namespace imports (`import * as cp`) | IN SCOPE | §4: the import line may span lines (collect courses from `{` to `}` across lines); a namespace import (`import * as cp`) counts as covering nothing, so any `cp.*` use still fails; pinned as a unit case |
| S11 | §8.5's write list omits the npm global prefix (`npm install -g agent-browser`) and `agent-browser install`'s browser download; lifecycle scripts are unvetted installs too | IN SCOPE | §8.5 adds both to the write set and a line: `npm install -g`, `cabal install` and `agent-browser install` run package lifecycle scripts as the user (all opt-in or fixed-version; not silent) |
| S12 | `scripts/setup-walkthrough.sh` writes fixed `/tmp/seal-walk`, `/tmp/walk-*` paths (symlink/race) | PRE-EXISTING, but the file is being touched | fix in the same change: `mktemp -d` for the walk home, log and body files |

## Revision log — rev 15 → rev 16 (architect round 5)

| # | Finding | Bucket | Fix in rev 16 |
|---|---|---|---|
| H1 | The "appears anywhere in the file" wording makes assertion 5 fail on the file the design itself ships: `exec` is a prefix of `execFileSync` and `spawn` of `spawnSync`, so both "appear" and neither is in the import braces → `nodeImportCovers` returns `False` for a correct implementation | IN SCOPE | §4 assertion 5: the seven names are matched as **whole identifiers** — a match is an occurrence not preceded or followed by an identifier character (`[A-Za-z0-9_$]`), e.g. `exec` does not match inside `execFileSync`. Stated as the algorithm, with a worked example, and pinned by a parser unit case (`execFileSync` alone must yield True) |

## Revision log — rev 14 → rev 15 (architect round 4)

| # | Finding | Bucket | Fix in rev 15 |
|---|---|---|---|
| G1 | Claimed contradiction: the probe's branch 1 ("3.10.x at the script's install dir → `[skip]`") versus §11's "after the fallback, a re-run re-runs the install and exits 1" — the reviewer traced Homebrew's hlint to `/opt/homebrew/bin` and reasoned that the script's own PATH prepend puts it in branch 1 | CONSTRAINT CORRECTION — the premise is wrong twice: the script prepends `$(brew --prefix ghc@9.12)/bin` = `/opt/homebrew/opt/ghc@9.12/bin`, **not** Homebrew's bin; and branch 1 is the script's **own** install dir (`$HOME/.local/bin`, `~/.ghcup/bin`), which `brew install hlint` and `apt-get install hlint` never write to | the text is right; one clarifying sentence added to the note so the trace is not needed to see it: the fallback lands *outside* the script's install dir, so a re-run finds a non-3.10 on PATH, falls through to install, and fails as §11 says |
| G2 | `nodeImportCovers`'s candidate list is 4 of `node:child_process`'s 7 exports — `exec`, `execFile`, `fork` also pass unimported | IN SCOPE | §4 assertion 5 lists all 7: `exec`, `execFile`, `execFileSync`, `execSync`, `fork`, `spawn`, `spawnSync` (verified against `Object.keys(require('node:child_process'))`) |

## Revision log — rev 13 → rev 14 (product re-check 4)

| # | Finding | Bucket | Fix in rev 14 |
|---|---|---|---|
| E1 | §11 still states the rev-8 hlint rule ("after the fallback, a second run reports a `[note]`, re-running nothing") while §8.3/§10/§12 state rev 13's (install 3.10, failing again) — the fifth place was not rewritten | IN SCOPE | §11 rewritten to the rev-13 rule: after the fallback, the next run re-probes, re-runs `cabal install hlint-3.10`, fails the same way, exit 1 |
| E2 | §11's fallback is still macOS-only (`brew install hlint`) | IN SCOPE | both named: `brew install hlint` (macOS) / `apt-get install -y hlint` (Ubuntu) |
| E3 | Following the offered fallback leaves the script permanently exit-1 with no word about it, while "run it again" is the script's recovery idiom for every other step | IN SCOPE | §8.3 failure text adds one sentence: "once you install hlint 3.11 (or 3.5), each re-run of this script will report this same failure — no need to re-run it; `make lint` will use that version" — no state file |
| E4 | §10's `PATH0` case does not say which run executes it | IN SCOPE | §10: "the `PATH0` case runs against the Ubuntu shim environment (only there does `$HOME/.ghcup/bin` exist)" |
| E5 | rev 13's log buckets D3 `PRE-EXISTING (filed)` while fixing it | CONSTRAINT CORRECTION (bookkeeping) | D3 was IN SCOPE; noted here rather than rewritten |

## Revision log — rev 12 → rev 13 (product re-check 3)

| # | Finding | Bucket | Fix in rev 13 |
|---|---|---|---|
| D1 | The location rule drops the "pre-existing 3.11 → install 3.10" state: a developer who already had Homebrew's hlint 3.11 (or Ubuntu apt's 3.5) is told to live with the wrong baseline (`[note]`, no install) — contradicting §12's own mitigation and §8.3's "the gate would mean different things on different machines" | IN SCOPE | **drop the carve-out; always install 3.10.** The probe is: hlint 3.10.x at the script's install dir (`$HOME/.local/bin`, `$HOME/.ghcup/bin`) → `[skip]`; else any hlint on PATH reporting 3.10.x → `[skip]`; else → `[cabal] cabal install hlint-3.10`. A different hlint anywhere (Homebrew 3.11, apt 3.5) does not stop the install — the printed exports put the install dir first so 3.10 wins. No state needed: after a successful install the probe finds 3.10 in the install dir first; after a failed install a rerun retries and fails the same way (exit 1, message names the fallback). §8.3 row, the note, and §10 rewritten |
| D2 | §10's PATH-snapshot case cannot pass: it says the shim `PATH` **contains** `$HOME/.ghcup/bin` and then asserts the export line prints — but §8.4 prints it only when it is **not** on the inherited PATH | IN SCOPE | §10: the shim `PATH` must **not** contain `$HOME/.ghcup/bin`; the script prepends it to its own PATH to run `ghcup`/`cabal`, and the report (on stderr) must still print the `export PATH=…ghcup…` line — which is what distinguishes a `PATH0` check from a live check |
| D3 | The fallback named on failure is macOS-only (`brew install hlint`); Ubuntu has no equivalent named | PRE-EXISTING (filed) | §8.3: the failure text names both fallbacks — `brew install hlint` (macOS) / `apt-get install -y hlint` (Ubuntu, 3.5) — and says `make lint` then runs that version |

## Revision log — rev 10 → rev 11 (designer re-check 2)

| # | Finding | Bucket | Fix in rev 11 |
|---|---|---|---|
| F5 residual | The macOS sample header says "all three directories are present" but the npm-prefix rule has three conditions (exists, not on `PATH0`, **not already one of the two listed**) — a reader with Homebrew's node would conclude the npm line always prints | IN SCOPE | sample header now: "the case where all three export lines print — each directory exists, is not on `PATH0`, and the npm prefix's bin is not one of the two above". The Ubuntu sample gets the same "illustrative" label |
| F6 | §12's npm-prefix risk row states the pre-rev-10 two-condition rule | IN SCOPE | row updated to the three-condition rule |
| F7 | The rev 10 log cites a line number that has since drifted | PRE-EXISTING (bookkeeping) | log entries refer to sections, not line numbers |

## Revision log — rev 9 → rev 10 (designer re-check)

| # | Finding | Bucket | Fix in rev 10 |
|---|---|---|---|
| F1 | §10's hlint case still discriminated by a "fallback marker" (the rev 9 N1 fix replaced it with location) | CONSTRAINT CORRECTION — the reviewer read rev 8's §10 before the rev 9 edit landed; §10 already says "discriminated by location" (rev 9) | no change needed |
| F2 | The `> plan.txt` example contradicts the stderr decision it illustrates: `> plan.txt` captures nothing when the report is on stderr | IN SCOPE | §8.4: the example becomes `2> plan.txt` (and `2>&1 \| tee` for a terminal copy) |
| F3 | The Ubuntu export block omits the npm-prefix line the bullet says applies to "both" | IN SCOPE | §8.4 bullet: the npm line is printed on both platforms **when the npm prefix's bin is not already one of the listed dirs** — on Ubuntu the tarball Node lives in `~/.local`, so `$(npm prefix -g)/bin` is `~/.local/bin`, already listed; the line appears only when it differs |
| F4 | The samples print "(counts as skipped)" as if it were output text | IN SCOPE | dropped from the Ubuntu sample — the counting rule is the spec, not the output |
| F5 | The macOS sample prints the npm-prefix export unconditionally while the rule says "when it exists and is not on PATH0" | IN SCOPE | §8.4: the samples are labelled "all three directories present" (illustrative); the rule is the bullet list |

## Revision log — rev 8 → rev 9 (product re-check 2)

| # | Finding | Bucket | Fix in rev 9 |
|---|---|---|---|
| N1 | R1's fix rests on a "fallback marker" nothing writes and the design forbids writing (§8.3's "no version bookkeeping, no state file"; §8.5's closed write set, "Nothing else") — and the fallback is run by the developer, not the script, so the script can never observe it | IN SCOPE | **discriminate on location, not a marker** (the stateless mechanism is already in the probe — it checks `$HOME/.local/bin/hlint` first, `~/.ghcup/bin/hlint` on Ubuntu): a non-3.10 `hlint` **in the script's own install directory** (`$HOME/.local/bin/hlint`, `$HOME/.ghcup/bin/hlint`) → not `[skip]`, install 3.10 over it; a non-3.10 `hlint` found **only elsewhere on PATH** (Homebrew's prefix — where only the developer-run fallback puts it) → `[note]`, no install. §8.3 row, the note, and §10's two states rewritten in those terms |
| N2 | §8.3's note still stated the unconditional "any later 3.11 → `[note]`" rule that §10 had already dropped; and the closing note read past tense before the fallback had run | IN SCOPE | the note now states the location rule; the closing note is worded for the *fallback message* ("if you install 3.11 instead, `make lint` may report a hint 3.10 would not") |
| N3 | §10's R5 assertion is made in `--print` mode, where §8.4 replaces the summary line — nothing to read a `skipped` count from | IN SCOPE | §8.4: `--print` prints `Dry run — nothing was installed. skipped N.` (the `skipped` count survives; `Installed`/`failed` do not), so the assertion has something to read |
| N4 | §10 still said "the stdout still contains the export line", contradicting §8.4's stderr rule | IN SCOPE | §10: "the report (on stderr) still contains the `export PATH=…ghcup…` line" |
| N5 | `agr` pends (listed in the pending paragraph) but is missing from the optional-tools list | IN SCOPE | §9's optional-tools line adds `agr` (not in the flake shell either — install via `cargo install` or its release binary) |

## Revision log — rev 7 → rev 8 (product re-check)

| # | Finding | Bucket | Fix in rev 8 |
|---|---|---|---|
| R1 | Rev 6's hlint-fallback terminal state (a 3.11 seen later is a `[note]`, no install) contradicts the §10 test case that says a 3.11 is *not* `[skip]` and the cabal install *is* emitted — and the probe row still says "different version → install" with no carve-out | IN SCOPE | §8.3 hlint row gains the carve-out ("a 3.11 left behind by the fallback → `[note]`, no install"); §10's case is rewritten to the two states (3.11 from the fallback → `[note]`; a 3.11 with *no* fallback marker → install once); §11 states the second run after the fallback |
| R2 | §8.3's `[note]` list does not name `age-plugin-yubikey`, though the rev 6 log says it does | IN SCOPE | §8.3 notes gain the line; the macOS sample already shows it |
| R3 | §9's CONTRIBUTING bullet still carries the "installs the same list" wording D6 recorded as wrong | IN SCOPE | already rewritten in rev 7 (the D6 text is in §9 now); re-check was against rev 6 |
| R4 | P3's fix log cites a §12 risk row that does not exist | IN SCOPE | §12 gains the `dev-backend`/`ghcid` row |
| R5 | P5's fix log cites count assertions §10 does not contain | IN SCOPE | §10's Ubuntu `--with ollama` case now asserts `skipped` includes it (and that no `[with]` line is printed) |
| R6 | §9's pending paragraph says `ollama` pends "unless `--with`" — on Ubuntu `--with` installs nothing, so it pends anyway | IN SCOPE | "(unless `--with`, and on Ubuntu always)" |
| R7 | "the three docs' optional-tools line" — README has no tool list today | IN SCOPE | §9 says: the tool list §9 itself creates in Development carries the optional-tools line |
| R8 | citation nits: README "Or GHC" bullet is :218 not :214-217; the Build-from-source fence is 311-326 | IN SCOPE | §9 cites README:214-220 and 311-326 |

## Revision log — rev 6 → rev 7 (designer/DX round 2)

D3 (= rev 6 P5) and D7 (= rev 6 P1) were already fixed in rev 6; the rest are
fixed here.

| # | Finding | Bucket | Fix in rev 7 |
|---|---|---|---|
| D1 | The §8.4 sample printed Homebrew's bin before `$HOME/.local/bin`, contradicting the ordering rule it illustrates | IN SCOPE | §8.4 sample reordered (`$HOME/.local/bin` first) and the sample is generated from the same statement as the bullet list |
| D2 | Stream and copy-paste safety: install.sh's helpers write to **stderr**; the design said stdout carries the PATH line and colour gates on `[ -t 2 ]`; and the export block has no in-place reason for its order | IN SCOPE | §8.4: the **report goes to stderr** (matching `scripts/install.sh:43-46`), colour gated on stderr being a tty, so `> file` captures nothing coloured and a terminal sees colour; stdout is unused. The export block carries a comment line: `# keep ~/.local/bin first — it holds hlint 3.10` |
| D3 | `[note]` counting for Ollama on Ubuntu contradicted the "note never counts" rule | IN SCOPE | fixed in rev 6 (P5): a `--with` answered by a `[note]` counts as one `skipped`, the `[with]` line is not printed; a merely optional tool gets an uncounted `[note]` |
| D4 | The §6 preflight hint is wrong advice when `PLAYWRIGHT_BROWSERS_PATH` is set — `npx playwright install` writes to the default cache, which the check does not look at | IN SCOPE | §6: the hint **branches** — variable unset → the `npx playwright install …` line; variable set → name the directory and say "unset PLAYWRIGHT_BROWSERS_PATH, or install into that directory" |
| D5 | The hint line is not copy-pasteable (`run: …   (in frontend/)`), and Linux `--with-deps` runs `sudo apt-get` | IN SCOPE | §6: the label is its own line, the command is alone on the next (`run in frontend/:` / `  npx playwright install chromium webkit`); on Linux the hint says `--with-deps` uses `sudo apt-get` for WebKit's system libraries |
| D6 | §9 would put "the setup script installs the same list" in CONTRIBUTING, but it does not install `age-plugin-yubikey` (no row), `ollama`/`agent-browser` (`--with`), on Ubuntu `ollama` is a `[note]`, and `codegraph`/`engram` have no automated install | IN SCOPE | §9: CONTRIBUTING's sentence is rewritten to the accurate split — the script installs the table (§8.3); `--with` extras are opt-in; `codegraph`, `engram`, `age-plugin-yubikey` are named as not installed |
| D7 | §9's README scope was too narrow (Prerequisites, :281-282, Build-from-source all say the opposite) | IN SCOPE | fixed in rev 6 (P1) |
| D8 | "see the log above" names a log the design never defines | IN SCOPE | §8.4: step command output is **streamed to stderr** as it runs (no capture file); "see the output above" is the failure line's wording |
| D9 | `[skip] … already on PATH` is false for the keg-only GHC and the `$HOME/.local/bin/hlint` probes — a reader would not add the export line and then get `ghc: command not found` | IN SCOPE | §8.4: the skip reason is `found <what> at <path>` (e.g. `found ghc 9.12.5 at /opt/homebrew/opt/ghc@9.12/bin/ghc`); never a PATH claim |
| D10 | The `[note]` annotation form is described but never shown, and "emitted after it" reads backwards for a reason | IN SCOPE | §8.4: the sample shows both forms — the annotation **before** its step line (`[note] ghc found ghc 9.4.7 — too old (need 9.12)` followed by `[ghcup] ghc …`), and the stand-in at the end |
| D11 | Tag→counter mapping unstated; `[with]` overlaps `[brew]`/`[npm]`/`[apt]`; `[node]` vs `[brew]` for Node on macOS | IN SCOPE | §8.4: explicit mapping — `[fail]`→failed, `[skip]`→skipped, `[brew]`/`[apt]`/`[ghcup]`/`[cabal]`/`[node]`/`[npm]`/`[with]`→installed; **`[with]` replaces the mechanism tag** for an opt-in extra (so `[with] ollama brew install ollama`, `[with] agent-browser npm install -g agent-browser`); Node is `[node]` on both platforms (not `[brew]`), so the tag names the tool |
| D12 | No Ubuntu sample | IN SCOPE | §8.4 gains a short elided Ubuntu sample: `[apt] sudo apt-get update` first, `[note] ghc … too old …` + `[ghcup] ghc …`, `[node] node …`, `[cabal] hlint …` |
| D13 | Wording/consistency: "Nothing is executed" for `--print` (probes run); `--print` never says whether the export block is shown; `[would]` alignment; ghcid note in two places; hlint line mixes command and justification; missing-`brew` has no message; unsupported-platform message not pinned | IN SCOPE | §8.4/§8.2: "no install command is run" (probes do run); `--print` **does** print the export block; `[would] <tool> <command>` padded like step lines; one closing-note place; the hlint justification moves to a `[note]`; missing `brew` on darwin gets its own line naming https://brew.sh; the unsupported message names what was detected (Darwin/Linux + ID/VERSION_ID), says nothing was changed, and gives the URL |

## Revision log — rev 5 → rev 6 (product round 2)

| # | Finding | Bucket | Fix in rev 6 |
|---|---|---|---|
| P1 | §9 only rewrote README's "Development" paragraph, but the README says the same wrong thing in two earlier places a non-Nix reader hits first: "**Or** GHC 9.12+ and Cabal — via GHCup" with no script and no tool table (`README.md:214-217`), and "no separate GHC or cabal install" (`README.md:281-282`), plus the "Build from source" block (`README.md:311-325`) | IN SCOPE | §9's README edit list now covers all four sites: the Prerequisites block names `./scripts/setup-dev.sh`, the line at 281-282 is replaced, and the Build-from-source block gains the script line before `cabal build`. Sequence stated: run the script → add the printed exports (or open a new shell) → `make check` |
| P2 | The `pendingWith` specs (`sshd`, `age-plugin-yubikey`, `engram`, `ollama`) are explained only in the PR, not where the developer looks | IN SCOPE | §9: a short README paragraph under the non-Nix path lists which specs legitimately report pending on each platform and says pending is not a failure |
| P3 | `make dev-backend` is in the documented target list but `ghcid` is not installed; the developer gets `ghcid: command not found` with no explanation | IN SCOPE | §9: the three docs annotate the `dev-backend` line ("needs `ghcid` — `brew install ghcid` / `cabal install ghcid`"); §12 risk row |
| P4 | The documented hlint fallback (`brew install hlint`, 3.11) re-opens non-idempotence: every re-run probes 3.11, rejects it, re-runs the cabal build that just failed, exits 1 | IN SCOPE | §8.3: a 3.11 accepted via the fallback is a terminal state — the failure text names the fallback and the `make lint` consequence, and the script's closing note says "hlint 3.11 installed instead of 3.10; `make lint` may report a hint 3.10 would not; re-run this script only after removing it". §11 states what the second run does afterwards |
| P5 | `[note]` count rule contradicts the Ubuntu `ollama` row ("counts it as skipped") — an implementer must guess whether a `[with]` answered by a `[note]` counts | IN SCOPE | §8.4: the counting rule now includes the mapping — **a `[with]` answered by a `[note]` counts as one `skipped` entry** (it was requested and not installed); a tool that is merely optional and not requested gets an uncounted `[note]`. §10's Ubuntu `--with ollama` case asserts the counts too |
| P6 | `age-plugin-yubikey` is absent from the table though `seal vault setup` offers YubiKey as "[recommended]" (`src/Seal/Vault/Commands.hs:188`); a non-Nix user picks it and hits "age-plugin-yubikey not found on PATH" (`src/Seal/Vault/Backend.hs:192`) | NEW REQUIREMENT (default DECLINE for installing it) | **declined** to install it (decision 1's list is the scope; the dev shell has it but the enumerated list does not). Documentation action taken instead under the existing scope: §8.3's `[note]` list and §9's README optional-tools line name `age-plugin-yubikey` (`brew install age-plugin-yubikey`, or a release `.deb` on Ubuntu) — operator may refuse the note itself |

## Revision log — rev 4 → rev 5 (CTO round 2)

| # | Finding | Bucket | Fix in rev 5 |
|---|---|---|---|
| C1 | macOS `cabal install hlint-3.10` cannot find GHC: GHC is keg-only and the design only said the *Ubuntu* branch prepends its bin directory to PATH; and hlint is not idempotent (the probe is `command -v hlint`, and `$HOME/.local/bin` is not on PATH until the user applies the exports) | IN SCOPE | §8.3: **both** branches prepend their tool directories to the script's own PATH (`$(brew --prefix ghc@9.12)/bin`, `$HOME/.local/bin` on macOS; `$HOME/.ghcup/bin`, `$HOME/.local/bin` on Ubuntu) before the hlint step; the hlint probe checks `$HOME/.local/bin/hlint` first, then `command -v hlint`. §10 adds a **stateful** second-run case: a shim records the install into a temp `HOME`, run 2 reports it present and re-runs nothing |
| C2 | Ubuntu never runs `apt-get update`; on a fresh 24.04 `/var/lib/apt/lists` is empty and the first `apt-get install` fails with "Unable to locate package" | IN SCOPE | §8.3: `[apt] sudo apt-get update` is the **first** Ubuntu step, emitted under `--print` too |
| C3 | `cabal install hlint-3.10` is now the load-bearing command on both platforms and was unverified; the CTO also asked whether the version-exact pin is needed (requirements fix "the same commands", not the same hlint version) | IN SCOPE | §11: recorded that Hackage's `hlint-3.10.cabal` declares `tested-with: GHC==9.12` and `base == 4.*` (checked 2026-12-27) — a cabal-file check, not a compile; the compile stays in the "not run here" list, with the **fallback** named (`brew install hlint` on macOS if `cabal install` fails). The exact pin is **kept** on all three paths (Nix shell is 3.10 — verified `hlint --version` → `HLint v3.10`); a 3.11-only hint would then fail locally and pass CI, or the reverse. The relaxation to `≥ 3.10` was considered and declined (§12 risk row) |
| C4 | The requirements' Notes say `gh` is "via GitHub's apt repo, not the archive", contradicting the design's `apt-get install -y gh` | CONSTRAINT CORRECTION | `packages.ubuntu.com/noble/gh` shows `gh 2.45.0-1ubuntu0.3` in the archive — the design's line is right and the requirements' parenthetical is inaccurate. §8.3 states the script adds **no third-party apt repo or keyring**; `apt-get install -y gh` is used as it is for the other archive packages |
| C5 | `git`, `openssl` and the GHC build deps are not in decision 1's enumeration | CONSTRAINT CORRECTION | they are consequences of the chosen mechanism (every build needs `git`: `flake.nix:172-175`; `TlsCertSpec` pends without `openssl`). §8.3 note says so; **named in the PR description** so the operator sees the three rows that exceed the enumerated list |
| C6 | The shimmed spec runs do not state an isolated `HOME`, though the script writes `$HOME/.ghcup`, `$HOME/.local`, `$HOME/.cabal` — a missed shim would touch the developer's real home | IN SCOPE | §10: every sandboxed run gets `HOME="$(mktemp -d)"` and a `PATH` containing **only** the shim directory (plus `/usr/bin:/bin` for `sh`/`basename`), and the spec asserts nothing was created outside the temp dir |
| C7 | Residual to say in the PR: on Ubuntu `openssh-client` is installed but no sshd runs, so the SSH-to-localhost specs pend (`ApiTestHarness.hs:483`) | CONSTRAINT CORRECTION (permitted: requirements "tests that need an external binary … report pending") | §11 note; named in the PR rather than left to be discovered |

## Revision log — rev 3 → rev 4 (architect round 3)

| # | Finding | Bucket | Fix in rev 4 |
|---|---|---|---|
| F1 | Assertion 5 is not expressible in §4's own API (no function named, mixes a unit case into the assertion list), and its pin is narrower than the failure it guards: `global-setup.ts` could use any `child_process` function it did not import, and `dirname` arrives through `node:path` which assertion 5 does not cover | IN SCOPE | §4 assertion 5 is now a **named pair of checks**: `nodeImportCovers :: Text -> Text -> Bool` (`nodeImportCovers "node:child_process" src` — every `execFileSync`/`spawnSync`/`execSync`/`spawn` identifier the file uses is in its import list) plus the `IN_NIX_SHELL` absence check. The underlying gap — `e2e/` is not type-checked by `tsc` (`frontend/tsconfig.json:21` includes only `src`) — is a **PRE-EXISTING** issue, filed separately, not fixed here |
| F2 | `[note]` has two incompatible roles: an annotation on a running step (old GHC) and a leaf line for a tool that installs nothing (ghcid, engram, Ollama-on-Ubuntu) — contradicting "one line per step" | IN SCOPE | §8.4: `[note]` is defined as an **annotation line**, attached to the step line it annotates (or the step it introduces); it is exempt from the one-line-per-step rule and from the `Installed`/`skipped`/`failed` counters. A tool that is never installed does not get a step line at all — it gets one `[note]` |
| F3 | The §8.4 sample has 7 step lines and a summary saying `Installed 12, skipped 4, failed 0` with no elision — an implementer cannot tell whether the counts are pinned | IN SCOPE | §8.4: the sample is marked `…` (elided) and the rule is stated: **only step lines count** (one `[skip]`/`[brew]`/`[apt]`/`[ghcup]`/`[cabal]`/`[node]`/`[npm]`/`[with]`/`[fail]` line = one count); `[note]` and `[would]` lines never count |
| F4 | Finding 5's fix re-opens non-idempotence: with a pre-existing Homebrew hlint 3.11 earlier on PATH, the probe still sees 3.11 on run 2 and re-runs `cabal install hlint-3.10` (a multi-minute compile) every time | IN SCOPE | §8.3/§8.4: the probe for hlint is `$HOME/.local/bin/hlint` (the path the script installs to) **first**, then `command -v hlint`; and the printed `export` lines are order-sensitive — `$HOME/.local/bin` must come **before** Homebrew's bin so the installed 3.10 wins; §8.4 says so |

## Revision log — rev 1 → rev 2

Round 1 of the gate did not complete: all five reviewer subagents hit a
provider rate limit (`too many requests`) and stopped before returning a
verdict. Four of their transcripts had reached findings; each was checked
against the tree before being accepted. Buckets per the gate's triage rule.

| # | Finding | Lens | Bucket | Action in rev 2 |
|---|---|---|---|---|
| 1 | `MakeTarget` carries only name and recipe, so assertion 4 (`check`'s prerequisites) cannot be expressed against the parser's output | Architect | IN SCOPE | §4: `mtPrereqs :: [Text]` added; assertion 4 uses it |
| 2 | Assertion 2's substring list (`nix develop`, `nix build`, …) is weaker than the frozen decision 3 ("no recipe … mentions `nix`") | Architect | IN SCOPE | §4: assertion 2 is now "no recipe line of a non-exempt target contains `nix`" |
| 3 | "19 `$(NIX)`-prefixed lines" — the file has 18 (`grep -c '\$(NIX)' Makefile` = 18; line 9 is the definition) | Architect | IN SCOPE | §2 corrected to 18 |
| 4 | The parser-rule sentence about "`.PHONY`'s variable form" is garbled; `.PHONY:` matches the stated rule and would be admitted as a target | Architect | IN SCOPE | §4: header names starting with `.` are excluded (drops `.PHONY`, `.DEFAULT_GOAL`) |
| 5 | Playwright's Linux default cache is `$XDG_CACHE_HOME/ms-playwright` when `XDG_CACHE_HOME` is set — `~/.cache/ms-playwright` is only the fallback (`playwright-core/lib/server/registry/index.js:333-334`) | Architect | IN SCOPE | §6: resolution follows Playwright's own rule (3 cases + `PLAYWRIGHT_BROWSERS_PATH=0` + `os.homedir()`) |
| 6 | A regex library would be a new test-suite dependency for assertion 3 | Architect | IN SCOPE | §4: assertion 3 is a plain line scan, no regex package |
| 7 | `make e2e` never runs `check:browsers` (`test:e2e` = `npm run build && playwright test`, `frontend/package.json:14`), so the new hint is in a code path the developer never reaches | Product | IN SCOPE | §6: `test:e2e` runs `check:browsers` before `playwright test` |
| 8 | `git` is missing from the tool table, yet `cabal.project` has 9 `source-repository-package` stanzas and `flake.nix:172-174` says a shell without `git` cannot resolve them — every build needs it | Product | IN SCOPE | §8.3: `git` row added |
| 9 | The frozen requirements name "npm's global bin directory" among the printed PATH lines; the design omitted it | Product, Designer | IN SCOPE | §8.4: printed when it exists and is not on `PATH` |
| 10 | Ubuntu install commands for the opt-in extras (`--with ollama`, `--with agent-browser`) are undefined | Product, Designer | IN SCOPE | §8.3: both defined; Ollama on Ubuntu is a `[note]` (its installer runs as root) |
| 11 | `--print` format is stated twice, differently ("prefixed `+ `" vs `[would] <tool> <command>`) | Designer | IN SCOPE | §8.4: one format; tags enumerated |
| 12 | The output tag vocabulary is not enumerated (only `[skip]`/`[brew]`/`[with]`/`[would]` appear; Ubuntu tags never defined) | Designer | IN SCOPE | §8.4: closed tag list |
| 13 | The summary reports failure *counts*, not the list the requirements ask for ("anything it could not install") | Designer | IN SCOPE | §8.4: one `[fail]` line per failure |
| 14 | §8.5's "no pipe from the network into a root shell" and "writes only `~/.ghcup`" overstate the posture: the GHCup bootstrap is HTTPS-piped to `sh` as the user (no checksum), and `cabal update`/`cabal install` also write `~/.cabal` and `~/.cabal/store` | Security | IN SCOPE | §8.5 rewritten to state the trust model and the actual write set; the `BOOTSTRAP_HASKELL_NONINTERACTIVE=1` dependency (what keeps the installer off the rc files) recorded |
| 15 | Node's SHA256 comes from the same origin over TLS — transport integrity, not authenticity | Security | IN SCOPE | §8.5 says so explicitly |
| 16 | `openssl` is in the dev shell and `TlsCertSpec` pends without it; the table omitted it | Product | IN SCOPE | §8.3: `openssl` row added (present on both platforms in practice → usually `[skip]`) |
| 17 | `gh` in the Ubuntu archive is 2.45 (2023); the dev shell has 2.89 | Product | PRE-EXISTING (informational) | §2 fact; no action — `gh` 2.45 satisfies every `gh` call Seal makes, and pinning a version is outside this change |
| 18 | README's Done-when 6 wording ("browser tests; downloads Playwright's browsers if needed") vs decision 2 ("print the command rather than downloading") | Product | CONSTRAINT CORRECTION | decision 2 governs the mechanism; the requirements' example line is descriptive. No design change |
| 19 | Should the script install `ghcid`? | Product | CONSTRAINT CORRECTION | decision 1's list is the scope; `ghcid` stays a documented optional extra (§8.3 note) |

## 1. What this changes

Seven items, one coherent change: the build works without Nix, and there is a
script that installs what that needs.

| # | Change | Why |
|---|---|---|
| 1 | `Makefile`: delete `NIX` and the `$(NIX)` prefixes | the build no longer requires `nix` |
| 2 | `test/Seal/Scripts/MakefileSpec.hs` (new): pins #1 | so it does not silently come back |
| 3 | `frontend/e2e/global-setup.ts`: prefer `cabal` on PATH, fall back to nix | `make e2e` outside Nix |
| 4 | `frontend/scripts/check-browsers.mjs` + `test:e2e` runs it | Playwright's own cache; the hint is on the path the developer hits |
| 5 | `scripts/setup-dev.sh` (new): installs the toolchain on macOS and Ubuntu 24.04 | "decently smooth" for someone who is not a Nix user |
| 6 | `scripts/setup-walkthrough.sh`: `cabal` on PATH, else nix | same as #3 |
| 7 | Docs: `README.md`, `CONTRIBUTING.md`, `.agents/agents.md` (symlinked as `AGENTS.md`), `test/Seal/Channel/CliSpec.hs` message | they say "never install GHC yourself" |

Nothing else. In particular: **no change to `flake.nix`**, no change to CI
workflows (the `test:e2e` step it would run is `if: false`; `check:browsers`
stays a separate CI step), no `--accept-flake-config` added anywhere
(requirements: out of scope), no wrapper program, no PATH-sniffing in `make`.

## 2. Verified baseline (read from the tree, not assumed)

| Fact | Where |
|---|---|
| `NIX := $(if $(IN_NIX_SHELL),,nix develop --command)`; **18** `$(NIX)`-prefixed recipe lines | `Makefile:9`, and lines 23,26,29,32,66,69,82,83,86,87,92,95,103,107,110,113,116,119 (`grep -c '\$(NIX)' Makefile` = 18) |
| `shell`, `dist`, `package`, `static` invoke `nix` directly (not via `NIX`) | `Makefile:122,125,130,137` |
| After removing `$(NIX) `, the only remaining `nix` in a recipe is in those four targets | `grep -n nix Makefile` |
| `hardened`'s recipe must keep `cabal build`/`cabal test` and `remote-only-untrusted` as text | `test/Seal/Tools/Exec/HardenedBuildSpec.hs:130-137` — still matches after the prefix is removed |
| A textual spec over a shipped script is established practice | `test/Seal/Scripts/InstallScriptSpec.hs` |
| Specs find the source tree via `SourceTree.sourceRootFor`; the Makefile is in `projectSrc`, so the nix check has it | `test/Seal/TestHelpers/SourceTree.hs:102`; `flake.nix:288-292` |
| `global-setup.ts` chooses `cabal` only when `IN_NIX_SHELL` is set | `frontend/e2e/global-setup.ts:27-31` |
| `lifecycleGateway.ts` already tries `cabal` first, then `nix develop` | `frontend/e2e/lifecycleGateway.ts:30-33` |
| `check-browsers.mjs` exits when `PLAYWRIGHT_BROWSERS_PATH` is unset, message "enter the Nix shell" | `frontend/scripts/check-browsers.mjs:6-10` |
| `test:e2e` = `npm run build && playwright test`; `check:browsers` is a separate script only CI's browser-tests step runs | `frontend/package.json:14-15`; `.github/workflows/gate.yml:318` |
| Playwright's own browsers directory: `PLAYWRIGHT_BROWSERS_PATH` if set (`0` → `playwright-core/.local-browsers`), else `$XDG_CACHE_HOME \|\| ~/.cache` on linux, `~/Library/Caches` on darwin, + `/ms-playwright` | `playwright-core/lib/server/registry/index.js:325-345` (observed in the local 1.49 npx copy; the rule is the same in `frontend`'s 1.64) |
| `frontend/.npmrc` sets `ignore-scripts=true`, so `npm ci` downloads no browser | `frontend/.npmrc` |
| `setup-walkthrough.sh` runs `nix develop --command cabal run …` | `scripts/setup-walkthrough.sh:24` |
| Docs text to replace: "Everything runs through the **Nix flake dev shell** — never install GHC…" | `README.md:362`, `CONTRIBUTING.md:185`, `.agents/agents.md:140` |
| `AGENTS.md` is a symlink to `.agents/agents.md` — edit the target only | `AGENTS.md -> .agents/agents.md` |
| `CliSpec`'s pending message tells the reader to run `nix develop --command cabal run seal -- tui` | `test/Seal/Channel/CliSpec.hs:208` |
| `cabal.project` has 9 `source-repository-package` git stanzas; `flake.nix:172-174` says a shell without `git` cannot resolve them — "which is every build from a fresh checkout" | `cabal.project:16-…`; `flake.nix:172-175` |
| `flake.nix` shell provides: node, age, age-plugin-yubikey, ripgrep, git, gh, openssh, rsync, tmux, ollama, curl, jq, sqlite, openssl, qrencode, agent-browser, engram, seal-codegraph; `shell.tools`: cabal, ghcid, hlint | `flake.nix:118-242` |
| Frontend deps require node `^22.22.2 \|\| ^24.15.0 \|\| >=26.0.0` | `frontend/package-lock.json` (`jsdom`, `w3c-xmlserializer` engines) |
| Ubuntu 24.04 archive: `ghc` is 9.4.7 (too old: `base >= 4.18`), `hlint` 3.5, `gh` 2.45, `ripgrep`, `tmux`, `jq 1.7.1`, `sqlite3`, `qrencode`, `age 1.1.1`, `git` all present | packages.ubuntu.com/noble (checked 2026-12-27) |
| Homebrew formulae exist: `ghc@9.12` (keg-only, 9.12.5), `cabal-install` (3.18.2.0), `hlint` (3.11), `node` (26.15.1), `age`, `age-plugin-yubikey`, `ripgrep`, `gh`, `tmux`, `jq`, `sqlite`, `qrencode`, `ollama`, `agent-browser`, `ghcid`, `git` | formulae.brew.sh (checked 2026-12-27) |
| No Homebrew formula and no npm package for `engram` / `codegraph` (fork) | formulae.brew.sh 404; npm 404 for `@mightybyte/codegraph` |
| GHCup metadata has GHC 9.12.5 bindists for x86_64/aarch64 Linux and aarch64/x86_64 Darwin | `ghcup-0.0.9.yaml` |
| GHCup 3rdparty metadata's `hlint 3.10` is **x86_64 only** (Linux + Darwin), no aarch64 → on an arm64 host, `cabal install` it instead | `ghcup-3rdparty-0.1.0.yaml` (hlint section) |
| Node publishes `https://nodejs.org/dist/latest-v26.x/SHASUMS256.txt`; v26 is LTS ("Lithium"), 26.15.1 on 2026-12-17 | nodejs.org/dist/index.json |

## 3. The Makefile (#1)

Delete line 9 (`NIX := …`) and the `$(NIX) ` prefix from each recipe line, so the
recipe is the bare command:

```make
build: frontend-build ## Build the library and executable (-Werror)
	cabal build all
```

Rewrite the header comment (`Makefile:1-6`) to say what is now true: recipes run
the tools on your `PATH`; either install them yourself (`scripts/setup-dev.sh`)
or run `make shell` to enter the Nix dev shell first, which puts them there.

`shell:`, `dist:`, `package:`, `static:` are unchanged and still call `nix`
directly — they are the Nix outputs by definition (and `package` shells out to
`nix eval` for the system string; out of scope to change).

`.PHONY` and `help` are unchanged. The `shell` target's help text gains
"(then run any other target inside it)".

**Why deleting rather than making `NIX` conditional on `PATH`** (operator
decision 4): inside `IN_NIX_SHELL` the variable is already empty, so the Nix
path is byte-identical either way; a `$(shell command -v …)` would add a rule
to explain and a case to test ("cabal on PATH *and* in a shell") with no user
who needs it. Outside Nix, a missing tool fails with the tool's own error.

## 4. The regression test (#2) — `test/Seal/Scripts/MakefileSpec.hs`

A new spec, wired in three places (`seal-harness.cabal` test-suite
`other-modules`, `test/Main.hs` import + run), reading the Makefile from
`SourceTree.sourceRootFor "Seal.Scripts.MakefileSpec"` (fails loudly, with the
fix named, when the tree can't be found — the reason `sourceRootFor` exists).

### Parsing (pure, exported for the spec's own unit cases)

```haskell
data MakeTarget = MakeTarget
  { mtName    :: Text
  , mtPrereqs :: [Text]
  , mtRecipe  :: [Text]
  }
parseMakefile :: Text -> [MakeTarget]
```

- **Target header**: a line that does not start with a tab, whose first `:` is
  present and whose part before it is non-empty, contains no whitespace and no
  `=`, and does not start with `.`. That admits `build:`, `check:`,
  `check-agents:`, `frontend/node_modules/.package-lock.json:`; it rejects
  `NIX := …`, `ARGS ?=`, `.DEFAULT_GOAL := help`, `.PHONY: …`, and comment
  lines (their pre-colon part has whitespace, or there is no colon).
- **Prerequisites**: the header's text after the first `:`, cut at a `##`
  comment, split on whitespace.
- **Recipe**: the lines *immediately* following the header that start with a
  tab, until a line that does not start with a tab and is not a continuation
  (the previous recipe line ended with `\`). Leading tab and trailing
  whitespace are stripped from each recipe line.
- No regex library: assertion 3 is a line scan (see below); `text` and
  `directory` are already test-suite dependencies (`seal-harness.cabal`
  test-suite `build-depends`).

### Assertions

1. **Parsed something** — `map mtName targets` contains `build`, `test`,
   `lint`, `check`, `hardened`, `shell`, `dist`, `package`, `static`,
   `frontend-test`, `frontend-install`, `frontend-build`, `check-agents`
   (anti-vacuity: a parser that returned `[]` must fail, not pass).
2. **No Nix outside the Nix-only targets** — for every target whose name is not
   in `{"shell", "dist", "package", "static"}`, no recipe line contains `nix`
   (as a substring of the line, lower-case) **or any reference to the `NIX`
   variable** — `$(NIX)`, `${NIX}`, `$NIX`, or `NIX` as a whole identifier
   (rev 17 S9, rev 18 N3: a re-introduced `$(NIX)` prefix has no lower-case
   `nix` in it, and `${NIX}`/`$NIX` would expand from the environment). This is
   the frozen decision 3's wording, not a weaker list of `nix <subcommand>`
   patterns.
3. **The variable is gone** — no **non-recipe** line of the file assigns `NIX`
   (rev 17 S9: Make accepts leading whitespace on a variable assignment, so a
   column-0 check would pass a `  NIX := …` re-add). A plain scan: for each
   non-tab line, find `NIX`, skip spaces, and check the next characters are an
   assignment operator (`=`, `:=`, `?=`, `+=`). A unit case pins an indented
   `  NIX := …` as a failure.
4. **The recipes really invoke the tools** — the `build` recipe has a line
   containing `cabal build`, `test` one containing `cabal test`, `lint` one
   containing `hlint`, and `check`'s `mtPrereqs` (as a set) contains `build`,
   `test`, `lint`, `frontend-test`, `check-agents`.
5. **A second pin, same file** (rev 25 M2 — simplified) — a direct textual
   pin on `frontend/e2e/global-setup.ts`, the repo's established style
   (`InstallScriptSpec`):
   - it contains no `IN_NIX_SHELL` (it was the wrapper that made the e2e
     launcher Nix-only);
   - its `node:child_process` import line names `spawnSync` (the replacement
     snippet imports `execFileSync` and `spawnSync`).

   The two checks are plain `T.isInfixOf` / line checks, with no exported
   helper and no unit cases. (An earlier rev had a `nodeImportCovers`
   analyzer over all seven exports; the plan-review gate showed that was more
   mechanism than the one-line change needs.) `frontend/e2e/` is not
   type-checked (`frontend/tsconfig.json:21` has `"include": ["src"]`) — that
   gap is **PRE-EXISTING**, filed as an issue, not fixed by this change.

`HardenedBuildSpec`'s existing assertion (the `remote-only-untrusted` lines
contain `cabal build` and `cabal test`) keeps passing untouched — the
substrings survive the prefix removal.

Unit cases for the parser use a small inline Makefile string (a header with
prerequisites, a recipe, a continuation line, a `VAR := x` line, a `.PHONY:`
line, a comment with a colon), so the parser's rules are pinned independently
of the real file.

## 5. e2e launcher (#3) — `frontend/e2e/global-setup.ts`

Replace the `IN_NIX_SHELL` ternary with the pattern `lifecycleGateway.ts:30-33`
already uses — probe `cabal` on PATH, fall back to `nix develop`:

`global-setup.ts:1` is `import { execFileSync } from 'node:child_process'` —
the replacement also needs `spawnSync`, so line 1 becomes:

```ts
import { execFileSync, spawnSync } from 'node:child_process'
```

and lines 27-31 become:

```ts
const useNix = spawnSync('cabal', ['--version'], { cwd: workspace, stdio: 'ignore' }).status !== 0
const cabal = (args: string[], output: 'pipe' | 'inherit') => execFileSync(
  useNix ? 'nix' : 'cabal',
  useNix ? ['develop', '--command', 'cabal', ...args] : args,
  { cwd: workspace, encoding: 'utf8', stdio: ['ignore', output, 'inherit'] },
)
```

Nothing type-checks this file: `frontend/tsconfig.json:21` includes only `src`,
so `tsc` in `npm run build` never sees `e2e/`. That is why §4 assertion 5 also
pins the import (a missing import would otherwise pass a textual check on
`IN_NIX_SHELL` alone).

Probed once per run. `IN_NIX_SHELL` is no longer consulted: inside the shell
`cabal` is on PATH, so the probe picks it; outside it with cabal installed,
same; outside it without cabal it uses nix. `lifecycleGateway.ts` unchanged.

## 6. Browser preflight (#4) — `frontend/scripts/check-browsers.mjs`

- **Directory**: resolved the way Playwright's own registry resolves it
  (`playwright-core/lib/server/registry/index.js:325-345`):
  - `PLAYWRIGHT_BROWSERS_PATH` set to `0` → `<playwright-core>/.local-browsers`
    (found the same way the script already finds `browsers.json`: via
    `require.resolve('playwright-core/package.json')`);
  - `PLAYWRIGHT_BROWSERS_PATH` set to anything else → that path;
  - otherwise `join(cacheDir, 'ms-playwright')` where `cacheDir` is
    `process.env.XDG_CACHE_HOME || join(os.homedir(), '.cache')` on Linux and
    `join(os.homedir(), 'Library', 'Caches')` on macOS.
  - `~` is never written literally; `os.homedir()` is used.
  - Unsupported platform → the error names the platform.
- **The check** (chromium, chromium-headless-shell, webkit folders from the
  installed `playwright-core`'s `browsers.json`) is unchanged.
- **On failure** it prints `missing <folder> in <dir>` lines and a hint, and
  exits 1 without downloading anything. The hint **branches on
  `PLAYWRIGHT_BROWSERS_PATH`** (rev 7 D4) and puts the command alone on its own
  line (rev 7 D5):
  - unset — the command, on macOS plain and on Linux with `--with-deps` (which
    uses `sudo apt-get` for WebKit's system libraries; the hint says so):

    ```
    run in frontend/:
      npx playwright install chromium webkit
    ```
    ```
    run in frontend/ (WebKit needs system libraries; --with-deps uses sudo apt-get):
      npx playwright install --with-deps chromium webkit
    ```
  - set — the variable wins over Playwright's default cache, so the npx line
    would install somewhere this check does not look:

    ```
    PLAYWRIGHT_BROWSERS_PATH=<dir> is set, and the browsers are not in <dir>.
    unset PLAYWRIGHT_BROWSERS_PATH to use Playwright's default cache, or install there:
      PLAYWRIGHT_BROWSERS_PATH=<dir> npx playwright install chromium webkit
    ```
- The "enter the Nix shell" message is gone.
- **`test:e2e` gains the preflight**: `frontend/package.json`'s `test:e2e`
  becomes `npm run build && npm run check:browsers && playwright test`. Without
  this the reworded message is in a script the developer never runs (rev 1's
  defect — finding 7). CI's browser-tests step calls `check:browsers` itself
  and its `test:e2e` step is `if: false`; a CI run with
  `PLAYWRIGHT_BROWSERS_PATH` set passes the preflight unchanged.

## 7. Walkthrough (#6) — `scripts/setup-walkthrough.sh`

```bash
if command -v cabal >/dev/null 2>&1; then CABAL=cabal
else CABAL="nix develop --command cabal"; fi
...
SEAL_HOME="$HOME_DIR" $CABAL run -v0 seal -- serve > /tmp/walk-server.log 2>&1 &
```

(`CABAL` is intentionally unquoted so the two-word form splits; the value is a
constant string in the script, never from input. The repo has no shellcheck
gate, and the Makefile uses the same idiom for `ARGS`.)

**The fixed `/tmp` paths are not changed here** (rev 28 M8 — the plan-review
gate scoped them out as outside the frozen baseline; they are a separate
issue). The file is touched only for the `$CABAL` switch.

## 8. The setup script (#5) — `scripts/setup-dev.sh`

Bash, `set -euo pipefail`, bash-3.2-clean (macOS `/bin/bash`), no dependency
beyond `curl`, `tar`, `shasum`/`sha256sum`, `uname`. Style follows
`scripts/install.sh` (`info`/`ok`/`warn`/`die`, colour only when stderr is a tty,
`sha256_of` with the same `sha256sum`/`shasum` fallback).

### 8.1 CLI

```
setup-dev.sh [--print] [--with <tool>[,<tool>…]] [--help]
```

- `--print` (also `-n`): run the detection and the "is it already installed"
  probes, then print each remaining step's line tagged `[would]` instead of
  running its command. **No install command is run** (the probes — `command -v`,
  `--version`, `brew --prefix` — do run). The export block is printed too.
- `--with ollama,agent-browser` — opt-in extras (requirements decision 1). The
  accepted names are a closed list: `ollama`, `agent-browser`, `engram`,
  `codegraph`. Anything else → usage error (exit 1) naming the allowed set,
  with nothing run. `engram` and `codegraph` are accepted and print a `[note]`
  saying there is no automated install here (no formula, no npm package) plus
  the upstream URL. Splitting: the value is split on commas; an empty token, a
  duplicate or leading/trailing whitespace is normalised (trim, drop empties)
  before the closed-list check, and an empty `--with` is a usage error.
  **--with is validated before platform detection and before any step** (rev 17
  S4): an unknown name exits 1 with the step log empty on both paths.
- `--help`: the usage text, exit 0, no side effects.

### 8.2 Platform detection

- `uname -s` → `Darwin` or `Linux`; anything else → unsupported message, exit 1,
  nothing run.
- On Linux, read `/etc/os-release` (overridable with `SEAL_SETUP_OS_RELEASE`, a
  **test-only** seam named in the script header): supported only when
  `ID=ubuntu` and `VERSION_ID` starts with `24.04`. Anything else → the same
  unsupported message, exit 1, nothing run. The file is **parsed** with
  `grep`/`sed` and quotes stripped — it is never `source`d (rev 17 S6).

The unsupported message (rev 7 D13) names **what was detected** (`Darwin`/`Linux`
and, on Linux, `ID`/`VERSION_ID`), says nothing was changed, lists what is
supported (macOS with Homebrew, Ubuntu 24.04), and gives a URL:

```
setup-dev.sh: unsupported platform: Linux (ID=debian, VERSION_ID="12")
Nothing was changed.
This script supports macOS (with Homebrew) and Ubuntu 24.04.
  * install the tools by hand — the list is in README.md § Development
  * or use Nix — https://nixos.org/download
```

### 8.3 The tool table

Each entry: a name, a **probe**, and one command per platform. "Already present
→ skip and report" is what makes the script idempotent — no version
bookkeeping, no state file.

**First on Ubuntu: `[apt] sudo apt-get update`** (rev 5 C2). A fresh 24.04 has
an empty `/var/lib/apt/lists`, so the first `apt-get install` would fail with
"Unable to locate package"; the update runs first, and `--print` emits it too.
On macOS there is no equivalent step (`brew` refreshes its own index).

**`brew` is checked before anything else on macOS** (rev 32 M19): a missing
`brew` prints the pinned `[fail] brew  not found — https://brew.sh` and exits 1
— the check runs **before** the PATH prepend, so `$(brew --prefix ghc@9.12)`
under `set -e` cannot abort 127 first. With `brew` present,
`brew --prefix ghc@9.12` prints `/opt/homebrew/opt/ghc@9.12` (the keg-only
prefix), which is what the prepend uses.

**Both branches prepend their tool directories to the script's own `PATH`**:
macOS `"$(brew --prefix ghc@9.12)"/bin` only (rev 31 M13 — nothing installs into
`$HOME/.local/bin` on macOS now); Ubuntu `$HOME/.ghcup/bin` and
`$HOME/.local/bin` (the Node tarball's symlinks). The keg-only GHC is found by
the probe through it (`brew --prefix`), and on Ubuntu the GHCup-installed
`ghc`/`cabal` must be on the script's own PATH to be probed.

| Tool | Probe | macOS (Homebrew) | Ubuntu 24.04 |
|---|---|---|---|
| *(apt index)* | — | — | `sudo apt-get update` |
| `git` | `command -v git` | `brew install git` | `apt-get install -y git` |
| GHC 9.12 | (`command -v ghc` **or** `"$(brew --prefix ghc@9.12)"/bin/ghc`) **and** its version is 9.12.x | `brew install ghc@9.12` | GHCup: `ghcup install ghc 9.12.5 --set` |
| cabal | `command -v cabal` | `brew install cabal-install` | GHCup: `ghcup install cabal recommended --set` |
| hlint | `command -v hlint` (any version accepted; a `[note]` flags a version other than the Nix shell's 3.10) | `brew install hlint` | `apt-get install -y hlint` |
| Node (≥26, or ≥24.15, or ≥22.22) | `node -v` parsed against that range | `brew install node` | official tarball from `latest-v26.x`, SHA256 against `SHASUMS256.txt`, unpacked into a fresh `mktemp -d`, then moved to `~/.local/lib/node`; symlinks in `~/.local/bin` — fetch with `env -i PATH="$PATH" HOME="$HOME" curl -q -fsSL --proto '=https' --tlsv1.2` (`env -i` so `https_proxy`/`CURL_CA_BUNDLE`/`SSL_CERT_FILE` cannot redirect the fetch or swap the trust store, and `-q` first so `~/.curlrc` cannot either; rev 19 F3, rev 20 G1), checksum line an **exact two-field match** (via `grep`/`sed` — no `awk`/`cut`/`tr`) on the tarball's file name (exactly one line must match) (rev 17 S3) |
| `age` | `command -v age` | `brew install age` | `apt-get install -y age` |
| `openssl` | `command -v openssl` | `brew install openssl@3` (macOS's `/usr/bin/openssl` LibreSSL satisfies the probe → usually skipped) | `apt-get install -y openssl` |
| `ripgrep` | `command -v rg` | `brew install ripgrep` | `apt-get install -y ripgrep` |
| `tmux` | `command -v tmux` | `brew install tmux` | `apt-get install -y tmux` |
| `jq` | `command -v jq` | `brew install jq` | `apt-get install -y jq` |
| `sqlite3` | `command -v sqlite3` | `brew install sqlite` | `apt-get install -y sqlite3` |
| `qrencode` | `command -v qrencode` | `brew install qrencode` | `apt-get install -y qrencode` |
| `gh` | `command -v gh` | `brew install gh` | `apt-get install -y gh` |
| `curl`, `rsync`, `ssh` | each | present on macOS → skipped | `apt-get install -y curl rsync openssh-client` |
| GHC build deps | — | Xcode CLT (brew pulls it in) | `apt-get install -y build-essential libffi-dev libgmp-dev libncurses-dev pkg-config zlib1g-dev` |

**Opt-in extras (`--with`)** — the two that are automated:

| Extra | macOS | Ubuntu 24.04 |
|---|---|---|
| `ollama` | `brew install ollama` | `[note]` — Ollama publishes no Ubuntu package and its installer runs as root and registers a system service; the script prints `https://ollama.com/download` and the `curl -fsSL https://ollama.com/install.sh \| sh` line for the developer to run themselves, and counts it as skipped |
| `agent-browser` | `brew install agent-browser`, then `agent-browser install` | `npm install -g agent-browser`, then `agent-browser install` |

Notes:

- **hlint: no exact pin** (rev 30 M11, operator decision 6). The script runs
  the platform package manager's hlint — `brew install hlint` (macOS, 3.11) or
  `apt-get install -y hlint` (Ubuntu, 3.5) — and accepts whatever version is
  found (`command -v hlint` → `[skip]`). A `[note]` reports version skew when
  the found hlint is not the Nix shell's `HLint v3.10`:
  "hlint 3.11 — the Nix dev shell has 3.10; `make lint` may report a different hint".
  The requirements ask for the same *commands* on both paths, not the same
  version; an exact pin also broke "skips what is already installed" once a
  fallback was taken (§12).
- **No third-party apt repository or keyring** (rev 5 C4). Every Ubuntu package
  comes from the archive as shipped — including `gh` (`gh 2.45.0-1ubuntu0.3` is
  in noble; verified on packages.ubuntu.com). The script never runs
  `add-apt-repository`, never downloads a `.deb`, and never writes outside
  what `apt-get install` writes.
- **Three rows exceed decision 1's enumerated list** (rev 5 C5): `git`
  (`flake.nix:172-175` — a shell without `git` cannot resolve the 9
  `source-repository-package` stanzas; every build fails without it),
  `openssl` (`TlsCertSpec` pends without it), and the GHC build deps
  (`build-essential libffi-dev libgmp-dev libncurses-dev pkg-config zlib1g-dev`
  — GHC's own dependencies). They are consequences of the mechanism, and the PR
  description names them so the operator sees them.
- `ghcid` (for `make dev-backend`) is **not** installed: the requirements'
  decision-1 list does not name it. The script's closing note mentions
  `brew install ghcid` (macOS) / `cabal install ghcid` (Ubuntu) as optional.
- `age-plugin-yubikey` is **not** installed either (rev 8 R2): `seal vault
  setup` offers the YubiKey backend as "[recommended]" (`src/Seal/Vault/Commands.hs:188`),
  and without the binary it reports "age-plugin-yubikey not found on PATH"
  (`src/Seal/Vault/Backend.hs:192`). The closing note names it:
  `brew install age-plugin-yubikey` (macOS) / a release `.deb` (Ubuntu).
- `openssh` is not installed on macOS (the OS ships `ssh`/`ssh-keygen`/`sshd`).
- apt runs as `sudo apt-get` unless already root (`id -u` = 0).
- GHCup bootstrap only when `~/.ghcup/bin/ghcup` is missing:
  `env -i PATH="$PATH" HOME="$HOME" curl -q --proto '=https' --tlsv1.2 -sSf https://get-ghcup.haskell.org | env -i PATH="$PATH" HOME="$HOME" BOOTSTRAP_HASKELL_NONINTERACTIVE=1 BOOTSTRAP_HASKELL_MINIMAL=1 sh`
  then `ghcup install ghc 9.12.5 --set`, `ghcup install cabal recommended --set`.
  **Both sides of the pipe run under `env -i`** (rev 18 N1, rev 20 G1): `PATH`
  and `HOME` are all either process inherits, plus the two flags the script
  sets. Every inherited **variable** is gone, so no deny-list is needed —
  including the ones that would otherwise redirect the fetches:
  `https_proxy`/`HTTPS_PROXY`/`all_proxy` (redirect), and
  `CURL_CA_BUNDLE`/`SSL_CERT_FILE`/`SSL_CERT_DIR` (substitute the trust store).
  `-q` is still first: `env -i` does not stop curl reading `$HOME/.curlrc`.
  **One thing is deliberately inherited: the caller's `PATH`** — the bootstrap
  needs `curl`, `sh`, `tar`, `mkdir` from it — and that is the residual: a
  `PATH` with a writable or `.` entry is a hijack surface for a piped installer
  (rev 19 F2, rev 20 G2).
  Why it matters (rev 17 S1): the upstream bootstrap honours
  `BOOTSTRAP_HASKELL_ADJUST_BASHRC` from the environment — if a developer has
  it exported, `ask_bashrc` returns 1 and `adjust_bashrc` appends to
  `~/.bashrc` **regardless** of `NONINTERACTIVE`. `GHCUP_INSTALL_BASE_PREFIX`
  and `GHCUP_USE_XDG_DIRS` likewise relocate the install (the XDG one puts the
  binary in `$XDG_BIN_HOME`). `env -i` removes the lot; any future upstream
  switch is covered without the script knowing its name.
  `BOOTSTRAP_HASKELL_NONINTERACTIVE=1` is what keeps the no-rc-edit promise on a
  clean environment: with it set, `ask_bashrc` answers 0 and `warn_path` prints
  a hint instead of writing. `BOOTSTRAP_HASKELL_MINIMAL=1` is load-bearing for
  *scope*: without it the bootstrap also installs its own GHC and cabal, which
  this script then installs a second time. §10 pins the `env -i` line textually
  and asserts the temp `$HOME` has no rc file after a sandboxed run.
- The GHC probe accepts only 9.12.x: an older GHC (Ubuntu's 9.4) prints a
  `[note]` line — "found ghc 9.4.7 — too old (need 9.12)" — and the GHCup step
  still runs; the step itself is `[ghcup]`, never `[skip]`, so the "skipped"
  count stays honest.
- **Ubuntu ordering:** the apt step (`curl rsync openssh-client git` and the
  GHC build deps) runs **first** on Ubuntu, before the Node tarball and the
  GHCup bootstrap, because both of those need `curl`. On a minimal Ubuntu box
  where `curl` is missing, the script's own prerequisite check happens after
  that step rather than before it.

### 8.4 Output

**Stream.** The report goes to **stderr**, matching `scripts/install.sh:43-46`
(its `info`/`ok`/`warn`/`die` all write to stderr), with colour gated on stderr
being a tty — so a terminal sees colour and `2> plan.txt` captures the plan
uncoloured. (`> plan.txt` would capture nothing: stdout is not used.) For a
copy on screen and in a file: `2>&1 | tee plan.txt`.

**Tag vocabulary (closed list)**: `[skip]`, `[brew]`, `[apt]`, `[ghcup]`,
`[node]`, `[npm]`, `[with]`, `[note]`, `[fail]`, and `[would]` in `--print`
mode. (`[cabal]` was dropped in rev 31 M14: with the hlint pin gone no step is
a `cabal install`.)

**One line per step**: tag, tool name (padded to a column), and the reason or
the command. `[note]` is an **annotation line**, not a step: it is printed
*immediately before* the step line it explains, is exempt from the
one-line-per-step rule and from every count. A tool that is never installed gets
no step line — one `[note]` at the end of the listing stands in for it.

**Counting rule.** Only step lines count. `[fail]` → `failed`; `[skip]` →
`skipped`; `[brew]`, `[apt]`, `[ghcup]`, `[node]`, `[npm]`, `[with]`
→ `installed`. `[note]` and `[would]` never count — **with one exception**: a
`--with` request answered by a `[note]` (Ollama on Ubuntu; `engram`/`codegraph`
on either platform — requested, not installed) counts as one `skipped`, and no
`[with]` line is printed for it. **`[with]` replaces the mechanism tag** for an
opt-in extra (`[with] ollama brew install ollama`, `[with] agent-browser npm
install -g agent-browser`). Node is tagged `[node]` on both platforms, not
`[brew]`/`[apt]` — the tag names the tool for the steps where the mechanism
differs.

**Skip reason** (rev 7 D9, rev 31 M15): `found <what> at <path>` — never
"already on PATH", which is false for the keg-only GHC (found through
`brew --prefix`, not on `PATH`). E.g.
`[skip]  ghc@9.12  found ghc 9.12.5 at /opt/homebrew/opt/ghc@9.12/bin/ghc`.

**Step command output is streamed to stderr as it runs** (no capture file), so a
failure line says "see the output above".

macOS sample (elided — `...` marks omitted steps; **illustrative**: the form is
pinned, not the totals, and it shows the case where both export lines print):

```
[skip]  jq           found jq at /opt/homebrew/bin/jq
[skip]  openssl      found openssl at /usr/bin/openssl
[brew]  git          brew install git
[brew]  ghc@9.12     brew install ghc@9.12
[brew]  hlint        brew install hlint
[note]  hlint        3.11 — the Nix dev shell has 3.10; `make lint` may report a different hint
...
[with]  ollama       brew install ollama
[note]  ghcid        not installed (optional: brew install ghcid)
[note]  age-plugin-yubikey  not installed (brew install age-plugin-yubikey)

Installed 12, skipped 4, failed 0.

Add to your shell config (this script does not edit it):
  export PATH="$(brew --prefix ghc@9.12)/bin:$PATH"
  export PATH="$(npm prefix -g)/bin:$PATH"
```

Ubuntu 24.04 sample (elided; illustrative — form pinned, not totals; two export lines print, because the tarball Node makes the npm prefix equal to the listed `~/.local/bin`):

```
[apt]   apt-index    sudo apt-get update
[apt]   git          apt-get install -y git
[note]  ghc          found ghc 9.4.7 — too old (need 9.12)
[ghcup] ghc          ghcup install ghc 9.12.5 --set
[ghcup] cabal        ghcup install cabal recommended --set
[apt]   hlint        apt-get install -y hlint
[note]  hlint        3.5 — the Nix dev shell has 3.10; `make lint` may report a different hint
[node]  node         official tarball 26.x, sha256 checked, into ~/.local/lib/node
...
[note]  ollama       not installed — https://ollama.com/download

Installed 14, skipped 3, failed 0.

Add to your shell config (this script does not edit it):
  export PATH="$HOME/.ghcup/bin:$PATH"
  export PATH="$HOME/.local/bin:$PATH"
```

**The printed `export` lines are no longer order-sensitive** (rev 30 M11: the
hlint pin that forced the order is dropped). `$(brew --prefix ghc@9.12)/bin`
is keg-only so it is always worth printing.

- On failure the step line is `[fail]  <tool>  <the command> exited <n>`, the
  summary counts it, and a `Failed:` block repeats one line per failure:

  ```
  Installed 11, skipped 4, failed 1.

  Failed:
    hlint   brew install hlint exited 1 (see the output above)
  ```

- In `--print` mode no install command is run (the probes do run); a step that
  would run prints `[would] <tool> <command>` (same padding as a step line),
  skips stay `[skip]`, a `[note]` stays `[note]`, and the export block **is**
  printed; the summary line is `Dry run — nothing was installed. skipped N.`
  (the `skipped` count survives so a dry run can still be asserted; no
  `Installed`/`failed` counts).
- The printed `export` lines cover only directories that exist and are not on
  the PATH the script **inherited at start-up** (snapshot it as `PATH0` before
  the script mutates its own `PATH` — the branches prepend their tool
  directories to run `ghcup`/`cabal`/`ghc` in the same invocation, so a live
  check would find them already there and print nothing):
  - macOS: `$(brew --prefix ghc@9.12)/bin` (keg-only — without it `ghc` is not
    found);
  - Ubuntu: `$HOME/.ghcup/bin`, then `$HOME/.local/bin` (Node) when not on
    `PATH0`;
  - both: `$(npm prefix -g)/bin` when that directory exists, is not on `PATH0`,
    and is not already one of the directories listed above — on Ubuntu the
    tarball Node lives in `~/.local`, so the npm prefix's bin is `~/.local/bin`
    (already listed) and the line is not repeated; it appears when the prefix
    differs.
- Exit code: 0 when every step installed or skipped; 1 when any install failed
  (the remaining steps still run; every failure is listed), or on an unsupported
  platform / missing `brew` on darwin (`[fail] brew  not found — https://brew.sh`
  as a line, exit 1) / missing `apt-get` on Ubuntu / unknown `--with` name.

### 8.5 Trust model and what it writes

Stated plainly, because rev 1 overstated it:

- **The GHCup bootstrap is fetched over HTTPS and piped to `sh`, running as
  the user.** It is the installer GHCup documents on haskell.org. Its integrity
  rests on TLS to `get-ghcup.haskell.org` and then to `downloads.haskell.org`
  — upstream's bootstrap does not check a published checksum for the `ghcup`
  binary itself. The script does not wrap it in `sudo`; it runs as the invoking
  user through `env -i` (see §8.3), which strips every inherited **variable**
  (any `BOOTSTRAP_HASKELL_ADJUST_BASHRC` / `GHCUP_*`, any proxy or CA-bundle
  variable, included — the caller's `PATH` being the one thing passed through),
  and so writes under `~/.ghcup` (plus its own cache there) on a default
  machine. It is not a
  root shell, but it is a network-to-shell pipe and is named as such here.
- **Both HTTPS fetches run under `env -i` and `curl -q`** (rev 19 F3, rev 20
  G1). Without that, a developer's `~/.curlrc` (`CURL_HOME`), an
  `https_proxy`/`HTTPS_PROXY`/`all_proxy` or a `CURL_CA_BUNDLE` /
  `SSL_CERT_FILE` / `SSL_CERT_DIR` would redirect the fetch or substitute the
  trust store; `--proto '=https' --tlsv1.2` does not defeat either.
- **Node's SHA256 check is transport integrity, not authenticity**: the digest
  comes from `SHASUMS256.txt` on the same host over TLS. It catches a truncated
  or corrupted download, not a compromised origin. The fetch requires
  `--proto '=https' --tlsv1.2`, the checksum line is an exact two-field match
  on the tarball name, and the tarball is unpacked into a fresh temp directory
  before being moved into `~/.local/lib/node` (rev 17 S3).
- **What it writes**: Homebrew's prefix (macOS) or `apt`'s system directories
  (Ubuntu, via `sudo`), `~/.ghcup`, `~/.local` (Node),
  `$(npm prefix -g)/bin` (`npm install -g agent-browser`, opt-in), the browser
  `agent-browser install` downloads, and the package managers' caches.
  (`~/.cabal` is **not** written: with the hlint pin dropped — rev 30 M11 —
  the script never runs `cabal update` or `cabal install`.) Nothing else.
- **Installs that run lifecycle scripts as the user are named, not hidden**:
  `npm install -g agent-browser` (opt-in) and `agent-browser install`
  (opt-in). They are as trusted as the registries they come from, which is
  the same trust as the GHCup bootstrap.
- **Never**: an edit to any shell rc file — the printed `export` lines are
  output, never appended, the GHCup bootstrap runs under `env -i` so no
  inherited `BOOTSTRAP_HASKELL_ADJUST_BASHRC` can make it edit one, and §10
  asserts a sandboxed run leaves no rc file in the temp `$HOME`; anything
  under `~/.seal`; any secret read, printed or stored.
- **`sudo`** is used only for `apt-get` with package names from the script's
  own fixed table. No environment or command-line value reaches **`sudo`'s**
  argv (rev 17 S5) — the package list is literal text in the script, and
  `--with` is matched against a closed list, never passed through. (Other
  values do reach non-sudo arguments: `$HOME` reaches `--installdir`, and the
  `SEAL_SETUP_OS_RELEASE` test seam selects the os-release file.)
- No package manager is installed (requirements constraint).

## 9. Documentation (#7)

Both paths are documented at every place a reader arrives, not only the
"Development" section (rev 6 P1: the README's Prerequisites and its "no
separate GHC or cabal install" sentence are read *before* "Development").

- **`README.md` Prerequisites** (`README.md:214-220`) — the bullet list gains
  the non-Nix line: `./scripts/setup-dev.sh` installs GHC 9.12, cabal, hlint,
  Node and the runtime tools on macOS and Ubuntu 24.04 — "or install them
  yourself; the list is in Development". The "**Or** GHC 9.12+ and Cabal — via
  GHCup" bullet stays, but no longer implies that is all you need.
- **`README.md:281-282`** — replace "The Nix flake provides the whole toolchain,
  so `nix develop` is all the setup there is — no separate GHC or cabal
  install." with: two paths, `nix develop` (Nix) or `./scripts/setup-dev.sh`
  (no Nix; macOS/Ubuntu 24.04). This is the line that currently stops a
  non-Nix reader.
- **`README.md` "Build from source"** (`README.md:311-326`) — the
  `# Or Cabal (requires GHC toolchain)` block gains
  `./scripts/setup-dev.sh   # install the toolchain (macOS/Ubuntu 24.04)` as
  its first line.
- **`README.md` "Development"** — replace the "Everything runs through the Nix
  flake dev shell — never install GHC…" paragraph with two labelled paths:
  *With Nix* (`make shell`, then any target; the flake is the reproducible
  toolchain) and *Without Nix* (`./scripts/setup-dev.sh` once, then the printed
  exports (or a new shell), then any target; the prerequisite list and the tool
  table live here). State the order explicitly — run the script, apply the
  printed exports or open a new shell, then `make check`. Keep the target list,
  the SIGPIPE note (its example becomes `cabal test >test.log 2>&1`, Nix variant
  in the sentence), and the frontend note.
- **`README.md` — expected pending specs** (rev 6 P2) — one short paragraph under
  the non-Nix path: `cabal test` reports some specs **pending** (not failed)
  when an optional tool is absent — `sshd` (Ubuntu, unless a local sshd runs),
  `age-plugin-yubikey`, `engram`, `ollama` (unless `--with`, and on Ubuntu always — `--with ollama` there is a note, not an install), `agr`, `codegraph`.
  "Pending is not a failure — it means the binary that spec drives is not on
  `PATH`."
- **The three docs' target list** (rev 6 P3) — annotate `make dev-backend`:
  "needs `ghcid` — `brew install ghcid` (macOS) / `cabal install ghcid`
  (Ubuntu), optional".
- **The optional-tools line** (rev 6 P6, rev 8 R7) — the tool list §9 creates in
  Development (README has none today) ends with a line naming what the script
  does **not** install: `ghcid`, `age-plugin-yubikey`
  (`brew install age-plugin-yubikey`; on Ubuntu a release `.deb`), `engram`,
  `codegraph`, `agr` (not in the flake shell either — `cargo install` or its
  release binary), and `ollama` on Ubuntu. (`seal vault setup` offers the YubiKey
  backend as recommended — `src/Seal/Vault/Commands.hs:188` — and without the
  binary reports "age-plugin-yubikey not found on PATH" —
  `src/Seal/Vault/Backend.hs:192`.)
- **`CONTRIBUTING.md` "Development environment"** — same split; the
  `nix develop --command …` raw-command block gains the direct equivalents
  (`cabal build all`, `cabal test`, `hlint src/ test/ src-test-harness/`); the
  paragraph about the dev shell's tools (`CONTRIBUTING.md:220-231`) is rewritten
  **accurately** (rev 7 D6): the setup script installs the §8.3 table on macOS
  and Ubuntu 24.04; `ollama` and `agent-browser` are `--with` opt-ins (and on
  Ubuntu `ollama` is a note, not an install); `codegraph`, `engram` and
  `age-plugin-yubikey` are named as **not** installed by it.
- **`.agents/agents.md`** (→ `AGENTS.md`) "Development" — same split, kept short.
- **`test/Seal/Channel/CliSpec.hs:208`** — the pending message becomes
  `make tui` (works in both paths) instead of the Nix-specific command.
- `flake.nix`'s comments are **not** touched.

## 10. Tests (TDD order)

1. `test/Seal/Scripts/MakefileSpec.hs` — **written in the WU that makes the
   edit** (rev 28 M9): the Makefile assertions (1–4) are RED against today's
   Makefile and go GREEN when the `$(NIX)` prefixes are removed; the
   `global-setup.ts` pin (5) is RED against today's file and goes GREEN when
   the `spawnSync` probe replaces the `IN_NIX_SHELL` ternary. The cabal/Main wiring
   lands in that same WU.
2. `test/Seal/Scripts/SetupDevSpec.hs` (new) — the script is bash, so the spec
   combines:
   - **textual pins** (the `InstallScriptSpec` technique): contains the apt
     package list, the GHCup bootstrap line with both env vars **and the
     `env -i` on **both** the curl and the sh side of the bootstrap pipe**
     (rev 17 S1 → rev 18 N1 → rev 20 G1), `-q` first on both curl lines, the
     `sha256_of`-style verification,
     `--print` handling, the unsupported-platform message, the npm-prefix PATH
     line, and **no** rc-file write — asserted as: no line contains `>` **or**
     `>>` **or** `sed -i` together with a shell rc file name (`bashrc`,
     `zshrc`, `profile`, `bash_profile`) — and `tee -a` with one (rev 18 N4). The behavioural assertion
     is the real one: after a sandboxed run the temp `$HOME` contains **no**
     rc file (that is what catches the inherited `BOOTSTRAP_HASKELL_ADJUST_BASHRC`
     case, which no text pin can see).
   - **The shim table (authoritative)** (rev 32 M16–M18). One table, in this
     document; the prose lists that drifted from it are deleted. Every sandboxed
     run's `PATH` is the shim dir alone.

     | category | members | behaviour |
     |---|---|---|
     | **policy shims** | `brew`, `apt-get`, `sudo`, `ghcup`, `npm`, `agent-browser` | log argv, exit 0; a "successful install" writes a marker into the temp `$HOME` so a stateful second run sees the tool |
     | **fixtures** | `uname`, `id`, `curl`, `shasum`, `sha256sum` | `uname` is **per case**: `-s` → the case's platform (`Darwin` / `Linux`), `-m` → its machine; `id -u` → 0 on the Ubuntu e2e sandbox, real elsewhere; `curl` URL-aware (below); `shasum`/`sha256sum` print the fixture hash |
     | **pass-through wrappers** | `env`, `mktemp`, `grep`, `sed`, `basename`, `dirname`, `head`, `chmod`, `mkdir`, `mv`, `rm`, `cat`, `ln`, `sh` | log argv, then `exec <real path> "$@"` — the real path resolved at shim-generation time with `command -v -p <tool>`, **never** hard-coded `/usr/bin` (macOS has `mkdir`/`chmod`/`mv`/`rm`/`cat`/`ln` in `/bin`); `env` MUST forward (the bootstrap is `env -i … curl … \| env -i … sh`); the `sh` wrapper logs then `exec /bin/sh "$@"` |
     | **stub tools** | `git`, `ghc`, `hlint`, `cabal`, `node`, `age`, `openssl`, `rg`, `tmux`, `jq`, `sqlite3`, `qrencode`, `gh`, `rsync`, `ssh`, `tar` | "installed": exit 0, print a version (`tar` logs and exits 0 — the fixture tarball body is arbitrary bytes, no real archive is unpacked, rev 32 M18) |

     A negative case swaps a stub for one that prints the bad version (9.4.7
     ghc, `HLint v3.11`). The log path is **interpolated into each shim's
     text** (not `"$SHIM_LOG"`), because the script runs some under `env -i`.
     `cabal` is a stub present from the start (rev 9).
   - **The `curl` fixture is URL-aware** (rev 26 M5): the `SHASUMS256.txt`
     URL prints exactly one line `<hash>  <tarball file name>`; the tarball
     URL writes a body; the `sha256sum`/`shasum` shim prints the same
     `<hash>` — otherwise the Node step's exact two-field match finds zero
     lines and the Ubuntu e2e run can never reach `failed 0.`.
   - **The shim dir is self-sufficient**. With `PATH` = the shim dir alone, any
     coreutil the script calls that is not in the list fails every case at
     once — the script is therefore audited for bare commands (design rule:
     no `awk`/`cut`/`tr`; `grep`/`sed` only), and the list is stated in §10.
   - **sandboxed runs** use the table above; every run gets
     **`HOME="$(mktemp -d)"`** and a `PATH` of **the shim directory alone**
     (rev 18 N2: `/bin` is a symlink to `/usr/bin` on Ubuntu 24.04 — merged
     `/usr` — so a `/bin` tail is `/usr/bin`, which holds the real `sudo`,
     `curl`, `tar`, `shasum`; the shim dir must therefore carry everything the
     script and the piped `sh` need, which is why the coreutils are named) —
     the script writes
     `$HOME/.ghcup` and `$HOME/.local`, so a missed shim must
     land in the temp dir, never the developer's home (rev 5 C6). The shim
     `sudo` logs and **exits 1 unconditionally** (even in `--print`), so a
     sandboxed run can never reach a real elevated command. The spec asserts
     that nothing was created outside the temp dir and that the shim `sudo`
     log is empty after every sandboxed run. Cases:
     - `--help` exits 0 and logs no command;
     - unknown `uname` exits 1 and logs no command;
     - every run's report is on **stderr** and stdout is empty (rev 7 D2);
     - a `[skip]` line never contains the words "already on PATH" and does
       contain the path and version it found (rev 7 D9);
     - `--print` on darwin (shim `uname` → Darwin) emits `[would] … brew install …`
       and logs no installer call, and still prints the export block;
     - a second run with the shim reporting the tools present emits only
       `[skip]` lines (idempotence) and logs no installer call;
     - **a stateful second run** (rev 5 C1): the shim `brew`/`apt-get` writes
       a marker file into the temp `HOME` when it "installs" a tool, and the
       stub probes consult that marker; run 2 of the script reports those
       tools present and logs no install — the case that catches a probe that
       cannot see what run 1 installed;
     - **the keg-only GHC probe** (rev 3 finding 2): a shim `brew --prefix
       ghc@9.12` naming a directory with `bin/ghc` reporting 9.12.5, and no
       `ghc` on PATH → the GHC step is `[skip]`, and `brew install ghc@9.12`
       is not logged;
     - **an old GHC** (rev 3 finding 3): shim `ghc --numeric-version` → 9.4.7 →
       a `[note]` line names it as too old; the step is `[brew] ghc@9.12` on
       macOS and `[ghcup] ghc` on Ubuntu (never `[skip]`), and the summary's
       `skipped` count excludes it;
     - **hlint present** (rev 30 M11): stub `hlint --version` → `HLint v3.11`
       → `[skip]` with `found hlint 3.11 at <path>` plus the skew `[note]`;
       a 3.10 stub → `[skip]` with no `[note]`;
     - **the PATH snapshot** (rev 3 finding 4, rev 13 D2; runs against the Ubuntu
       shim environment — only there does `$HOME/.ghcup/bin` exist): the shim
       `PATH` does **not** contain `$HOME/.ghcup/bin`; the script prepends it to its own
       PATH to run `ghcup`/`cabal`, and the report (on stderr) must still
       contain the `export PATH=…ghcup…` line — the check is against the
       inherited PATH (`PATH0`), not the one the script builds, so this is what
       tells a `PATH0` check from a live one; and `bash` never appends to a rc
       file;
     - a failing brew (shim exits 1) → exit 1, a `[fail]` line, a `Failed:`
       block naming the tool, and the following steps still run;
     - `--with ollama` on darwin includes `brew install ollama`;
     - `--with nope` exits 1 and names the allowed set in stderr, with the
       step log **empty** — checked on the Ubuntu shim path too (rev 17 S4:
       `--with` is validated before the root `apt-get update` step);
     - after any sandboxed run the temp `$HOME` holds no rc file and the shim
       `sudo` log is empty (rev 17 S7/S8);
     - **a hostile environment does not reach the fetches** (rev 20 G1, rev 21
       H4) — on the **Ubuntu** sandbox: it exports
       `https_proxy=http://127.0.0.1:9` and `SSL_CERT_FILE=/nonexistent`, and
       the shim `curl` records the env it saw. The run logs **every** `curl`
       call with `https_proxy` and `SSL_CERT_FILE` unset (`env -i` reached
       each) — the GHCup bootstrap **and both Node fetches** (tarball and
       `SHASUMS256.txt`) — and the shim `sh` log shows the bootstrap arrived.
       The Node fetch goes through one `env -i … curl -q` helper; the pin
       (above) requires **every line of the script that invokes `curl`** to
       also contain `env -i` and `-q` — not the apt package list
       (`curl rsync openssh-client`) and not the printed ollama hint
       (`curl -fsSL https://ollama.com/install.sh | sh`), which are the two
       exempt lines (rev 24 L1). The behavioural side (the shim dir is the
       whole `PATH`, and the shim `curl` logs the env it saw) is the real
       guard against a bare `curl`;
     - `--with engram` prints a `[note]` and exits 0.
   - The Ubuntu path is exercised with `SEAL_SETUP_OS_RELEASE` pointing at a
     temp file (`ID=ubuntu`, `VERSION_ID="24.04"`) and the shimmed
     `apt-get`/`curl`/`ghcup`/`npm`, in **two run modes** (rev 22 J1):
     - the **`--print`** run: asserts the `apt-get install` line, the GHCup
       line, the `apt-get install -y hlint` line, and that `--with ollama`
       prints the `[note]` rather than running anything, no `[with]` line is
       printed, and the summary's `skipped` count includes it (rev 8 R5);
     - **one non-`--print` end-to-end run** on the shim sandbox — the run the
       hostile-env case (above) uses. **In this sandbox the shim `id` reports
       uid 0** (`id -u` → 0), so the script's "unless already root" branch
       runs `apt-get` directly and `sudo` is never invoked; the "shim `sudo`
       log is empty" assertion therefore still holds, and the run exercises
       the apt lines without a root command (rev 23 K2). The run also asserts
       the shim `apt-get` log is **non-empty** (the apt step really ran, rev
       24 L2) and its expected outcome — exit 0, every step shimmed to
       succeed, summary `Installed N, skipped M, failed 0.` (rev 24 L3).
   - A non-24.04 `os-release` (`ID=debian`) exits 1 with the unsupported
     message and runs nothing.
   - **missing `apt-get`** on Ubuntu (no shim) → `[fail] apt-get  not found`,
     exit 1 (rev 29 M10).
   - **unknown `uname` / non-24.04 `os-release` → exit 1 with the shim log
     empty** ("runs nothing"), asserted.
   - Specs that need a real `bash` guard with `findExecutable "bash"` and
     `pendingWith` like the rest of the suite.
3. `frontend/scripts/check-browsers.mjs` has no JS unit test today; its
   resolution is covered by running it twice in the verification step (with
   `PLAYWRIGHT_BROWSERS_PATH` set and unset).

Test-time budget: ~12 `bash` invocations of a script that only probes
`command -v` and logs a shim — a few hundred milliseconds total.

## 11. Verification (what is run, and where)

Run on this machine (macOS arm64, the tools already on `PATH` from Nix):

- `make check` **with `nix` hidden from `PATH`** — Done-when 1 and 2, by
  running with a shim `PATH` that has no `nix` (the dev-shell tools are still
  on PATH, so this proves the *build* needs no nix; it does not prove a host
  toolchain from scratch).
- `make check` inside the Nix shell — Done-when 3.
- `node frontend/scripts/check-browsers.mjs` with `PLAYWRIGHT_BROWSERS_PATH`
  unset (a) with an empty `HOME` — hint, and (b) with a temp `HOME` holding the
  three browser folders from `browsers.json` in `Library/Caches/ms-playwright`
  (macOS) / `.cache/ms-playwright` (linux) — **exit 0** (rev 29 M10: the passing
  run for the default-cache path Done-when 6 names); with it set to the
  shell's browsers (passes); set to an empty directory (set-branch hint); and
  set to `0` (`.local-browsers`).
- `bash scripts/setup-dev.sh --print` — the darwin plan; and the shimmed runs
  the spec performs — the Ubuntu plan and the unsupported path.
- `bash -n scripts/setup-dev.sh`, `bash -n scripts/setup-walkthrough.sh`.

**Not run here — stated in the PR rather than implied**: a real Homebrew
install (would install a second GHC on the operator's machine), a real
`npx playwright install`, and a real Ubuntu
24.04 run of the script. The PR's *How this was verified* says so; the Ubuntu
branch is covered only by `--print` against a shimmed environment until someone
runs it on a real 24.04 box. Also to be named in the PR: on Ubuntu,
`openssh-client` is installed but no `sshd` runs, so the SSH-to-localhost specs
report pending (`test/Seal/TestHelpers/ApiTestHarness.hs:483`) — permitted by
the requirements ("tests that need an external binary keep their existing
behaviour"), not a failure.

## 12. Risks

| Risk | Mitigation |
|---|---|
| A Nix user running bare `make build` outside the shell gets `cabal: command not found` | documented in the Makefile header, README, CONTRIBUTING; `make shell` is named there |
| `make dev-backend` fails with `ghcid: command not found` (not installed — decision 1) | the three docs annotate the `dev-backend` line: needs `ghcid` — `brew install ghcid` / `cabal install ghcid` |
| Ubuntu `hlint 3.5` / Homebrew `hlint 3.11` give different hints than the Nix shell's 3.10 | accepted (operator decision 6): the script installs the platform package manager's hlint and a `[note]` reports the skew; a hint 3.10 would not report may appear locally and pass CI, or the reverse |
| Ubuntu `ghc 9.4` shadows the GHCup 9.12 on PATH | the GHC probe requires 9.12.x; the printed PATH line puts `~/.ghcup/bin` first |
| Node from the tarball goes stale | resolved from `latest-v26.x` at run time; probe checks the lockfile's range |
| `npm install -g` lands in a directory not on `PATH` | the npm-prefix PATH line is printed when that directory exists, is not on `PATH0`, and is not already one of the listed directories |
| The text-based Makefile parser becomes brittle if the Makefile is restructured | parser rules are unit-tested against an inline sample; the spec fails loudly if the expected targets disappear |
| `check:browsers` in `test:e2e` breaks a CI run | the CI step is `if: false` today and runs inside `nix develop` with the browser path exported; note the flake's export is gated off x86_64-darwin (`flake.nix:158-164`), where the shell sets no browser path and the preflight correctly reports missing browsers |
| GHCup bootstrap integrity (TLS only) | stated in §8.5; run as the user; no `sudo`; documented in the script header |

## 13. Out of scope (from the requirements, restated so review does not reopen it)

The Nix cache prompt and `--accept-flake-config`; the contents of the dev shell;
Docker and `signal-cli`; Windows; packaging `seal` for users; historical design
docs; a container or devbox definition.
