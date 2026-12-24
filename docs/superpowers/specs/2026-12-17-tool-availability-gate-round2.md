# Tool availability — design review gate, round 2 findings and triage

Round 2 reviewed design revision 2. **Two of five reviewers reported**
(Architect, CTO — both NEEDS_REVISION); the **Security reviewer errored again**
on the same locked keyfile (`~/.seal/keys/machines/askpass: resource busy
(file is locked)`) and is not counted as an approval. The PM and Designer
approved revision 1's direction and were not re-run on revision 2; their round-1
blockers are all addressed (see the changelog at the top of the design).

Triage rule: the orchestrator assigns the bucket, never the reviewer.

## Verified against source

| # | Finding | Reviewer | Verification | Bucket |
|---|---|---|---|---|
| 1 | **`ToolScope` as a *single* value per tool cannot express a tool used on both planes.** `git` is also spawned **by the gateway** for config-repo versioning; `ssh` is also spawned **on the workspace machine** by a `git@…` clone | Architect (B1) | `Git/Repo.hs:143` `readProcessBinaryCwd … "git"` ← `gitCommitAll` (`Git/Repo.hs:133-136`) ← `Skills/Backend.hs:451,671` and `Agent/Def/Backend.hs:173,202`. `SourceControl/Clone.hs:258-263`: the remote deploy-key clone "uses the default ssh + the forwarded agent" | **IN SCOPE** — `tnScopes :: [ToolScope]`; `git` and `ssh` are both-scope |
| 2 | **§4.6's "append to the existing OS probe" has no seam**: `probeCommand` is a monomorphic `Text` CAF and `probeMachineConnection` takes no need list | Architect (B2) | `MachineProbe.hs:92` (CAF), `:168` (signature); callers `API.hs:2921`, `MachineProbeSpec.hs:74` | **IN SCOPE** — new signatures named in §4.6 |
| 3 | **The probe functions cannot deliver the server-rendered message**: `probeTools` takes no machine name and `parseToolProbe` neither name nor `MissingTool`, yet `tsMessage` must come from `renderMissingTool` which needs `mtMachine` | CTO (B1) | design rev 2 §4.5 vs §4.3, §7 | **IN SCOPE** — `probeTools` takes the machine; the probe fills `tsMessage`, the parser does not |
| 4 | **`–` / `codegraph` contradicts §3 and requirement 122**: §3 says an optional tool is listed only when in use, while §6.4's mockup shows `– codegraph Not in use` and its mark table keeps `–` | CTO (B2) | design rev 2 §3 vs §6.4, §11 | **IN SCOPE** — `–` dropped from the mark set; the fixture goes; an in-use optional tool that is missing gets its own rule |
| 5 | **§8.3's single-fact record has no merge rule** and would erase a good prior result, breaking `total`/`needed` (the requirements' "6 tools, 5 needed") | CTO (B3) | design rev 2 §8.3 vs §5, §6.3 | **IN SCOPE** — a per-tool merge; other tools keep their state and their `checked_at` |
| 6 | **§8.2 and §8.3 belong to no PR** in the rollout | CTO (B4) | design rev 2 §10 read | **IN SCOPE** — both land in PR 3; PR 1 alone leaves the clone reporting the raw `[exit code: 127]` output (honest, not Done #6) |
| 7 | **The runner seam drops `ShellCommand`** (`tprRun :: Text -> …` bypasses `mkShellCommand`), and the local probe has no injectable runner so its test would assert the developer's own PATH | CTO (B5) | `Tools/Args.hs:60-67` (`mkShellCommand`); `MachineProbe.hs:132,196` and `UntrustedIO.hs:1573` all use it; `UntrustedIO.hs:392` is the opcode arm, not a test seam | **IN SCOPE** — `ShellCommand -> IO …`; the local runner is threaded from the wiring site so a test injects one |
| 8 | **New records lack strict fields and derives** while every neighbour has them, and §11 needs `Eq` for `shouldBe` | CTO (B6) | `ConnectionTest` MachineProbe.hs:74-84, `Check` Health.hs:69-73, `ExecOutput` Capture.hs:156-157 all strict; `ExecOutput` derives `(Eq, Show)` | **IN SCOPE** — `!` on every field, `deriving stock (Eq, Show)` |
| 9 | `mkMachineName "local"` **refuses**, so the new routes must special-case `local` before parsing, the way `handleMachineTest` does | Architect (S) | `Config/Machines.hs:121-122`; `API.hs:2814` | **IN SCOPE** — stated in §6.2 |
| 10 | `CloneMissingTool` needs a branch in `runSetupRepo`'s `(target, status, isErr)` and in `renderCloneResult` | Architect (S) | `Repo.hs:556-565`, `:525-533` | **IN SCOPE** — stated in §8.2/§8.3 |
| 11 | `ConnectionTest` gains a field → all four constructions in `MachineProbe.hs` plus `handleMachineTest`'s early returns must carry `"tools": null` | Architect (S) | `MachineProbe.hs:172,184,187,189`; `API.hs:2908-2920` | **IN SCOPE** — stated in §6.1 |
| 12 | `HealthSources` gains a field → three construction sites | Architect (S) | `Serve.hs:444`, `HealthSpec.hs:33`, `SetupApiSpec.hs:708` | **IN SCOPE** — stated in §6.3 |
| 13 | rsync citation points at the spawn rather than the literal | Architect (S) | literal at `Session/AgentMetaCache.hs:233` | **IN SCOPE** — citation corrected |
| 14 | `docker`'s "needed" predicate has no config counterpart; derive it from the search provider + a localhost URL | Architect (S) | `Web/Search.hs:101-107`, `Web/SearXngSetup.hs:36-46` | **IN SCOPE** — §3 states the derivation |
| 15 | Use `MachineName` rather than raw `Text` for the machine in the new types; name the pure test targets; say `needed` counts only non-optional tools; each PR names its cabal registration and hlint | CTO (S1-S5) | — | **IN SCOPE** — §4.3, §6.3, §10, §11 |
| 16 | `parseOsProbe`'s `pair` maps a line with no `=` to `(line, "")` — safe only because the catalog is closed | Architect (S) | `MachineProbe.hs:124-126` | **IN SCOPE** — stated next to the "ignores unknown lines" claim |

## Constraint corrections

| # | Finding | Reviewer | Basis |
|---|---|---|---|
| — | none | — | No reviewer reopened a frozen decision |

## New requirements

| # | Finding | Reviewer | Disposition |
|---|---|---|---|
| — | none | — | — |

## Questions answered in revision 3

- **Architect Q1 — is gateway-side `git` a required tool at all?** Yes. The
  gateway's config-repo commit path (`gitCommitAll`) fails silently without it
  (`Git/Repo.hs:148-149` folds the launch failure into `ExitFailure 127`), which
  is exactly the class of failure this feature exists to surface. `git` is
  both-scope.
- **Architect Q2 — does `local` show a merged list or two groups?** One list,
  in catalog order. A tool may appear once whatever its scope, and
  `total`/`needed` count that machine's list.
- **CTO Q1 — does an older per-tool `checked_at` survive a single-fact record?**
  Yes. A failed op updates only the tool it observed; every other tool keeps its
  state and its own time.
- **CTO Q2 — an optional tool that is in use but missing?** It gets `✗` with its
  sentence, and it is **not** a warning: it is excluded from `missing[]`, from
  `CheckAttention`, and from `needed`.
- **CTO Q3 — does the local probe reuse the gateway's own environment?** Yes,
  verbatim. A `PATH` the operator set for the gateway is the answer, and `local`
  can legitimately report `missing_on_path` for a directory the gateway's own
  environment cannot see.

## What round 2 did not cover

The **Security** verdict is missing for the second time (the reviewer process
fails opening `~/.seal/keys/machines/askpass`, a file lock unrelated to this
design). Its four controls are stated in §9 and the security-facing facts were
verified by the orchestrator, but the gate cannot pass on that basis — see
"Gate status" in the design.
