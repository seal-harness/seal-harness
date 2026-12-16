# CI store population — 2026-12-15

Follow-up to item 3 of [`ci-speed-plan-2026-12-15.md`](ci-speed-plan-2026-12-15.md)
(§4): the "Populate Nix store with dependencies" step, **383 s on Linux and
984 s on macOS**, the second-largest step in the gate.

This records what was measured, what changed, and — at the end — what could
not be measured on the machine this was done on.

## 1. What the step actually does

`nix develop --command true` realises the dev shell's closure. On
`x86_64-linux` that closure is:

| | |
|---|---:|
| Derivation references in the shell's closure | 8 263 |
| Derivations `nix build --dry-run .#devShells…` wants | 472 |
| Distinct output paths among them | 1 313 |
| Derivations **fully** substitutable (every output cached) | **259** |
| Derivations that must actually be built | **213** |
| Download, compressed (`FileSize`) | **597 MB** |
| On disk, uncompressed (`NarSize`) | **5.91 GB** |

A derivation is only substitutable when *every* one of its outputs is in a
cache, so the per-output check matters:

- `cache.iog.io` alone: 168 of 472 fully substitutable.
- plus our S3 bucket: 259. The two are complementary — the S3 bucket covers
  the Hackage library set the pinned `nixpkgs` does not carry.
- **213 still have to be built**, i.e. 45 % of the closure is compiled on a
  store that has neither cache. That is not "download only", and it is a
  major contributor to the 383 s / 984 s.

**186 of those 213 are `-haddock` documentation derivations**, plus Hoogle
itself and its index — so §2 removes the bulk of the compilation, not just
some download.

Two consequences worth stating, because they shaped what follows:

- **`cache.iog.io` alone is not enough.** Our S3 bucket is what lifts
  substitutability from 168 to 259 — it covers the Hackage library set the
  pinned `nixpkgs` does not. The `nixConfig.extra-substituters` list needs
  both. Do not "simplify" it to one.
- **`NarSize` is uncompressed.** Quoting 7.6 GB (or 5.91 GB) as "what has to
  be downloaded" overstates the transfer by ~10×; the actual compressed
  download is 597 MB. The 5.91 GB is what lands in the store, which matters
  for the *cache save* budget, not for the download.

## 2. Defect (c): 1.34 GB of the closure is documentation nothing reads

`haskell.nix` defaults `shell.withHoogle` to `true`, and `withHaddock`
defaults to `withHoogle` (verified in `modules/shell.nix` of the pinned
haskell.nix source). With the default on, the shell's
`propagatedBuildInputs` name the **documentation output of every dependency**.

Measured share of the shell closure:

| | paths | uncompressed |
|---|---:|---:|
| `-haddock` / `-doc` outputs + Hoogle | 190 | **1.34 GB** |
| everything actually needed to run tools | 515 | 4.57 GB |

The largest single entries:

| path | size |
|---|---:|
| `ghc-9.12.4-doc` | 775 MB |
| `hoogle-with-packages` | 74 MB |
| `hoogle-exe-hoogle-5.0.19.0` | 50 MB |
| 186 × `*-haddock` lib outputs | 440 MB total |

Nothing in the repository consumes either. No `.nix`, `.yml`, `Makefile` or
script under version control mentions `hoogle`; `make check` runs `cabal`,
`hlint` and `npm`, never `hoogle`. The shell's `hoogle` command existed only
because haskell.nix puts it there by default.

**Change: `shell.withHoogle = false;` in `flake.nix`.** Measured effect on the
`x86_64-linux` dev shell:

| | before | after | Δ |
|---|---:|---:|---:|
| derivations wanted | 472 | 249 | **−223 (−47 %)** |
| **must actually be built** | **213** | **14** | **−199 (−93 %)** |
| `-haddock` outputs | 186 | 0 | −186 |
| download, compressed | 597 MB | 472 MB | **−125 MB (−21 %)** |
| on disk, uncompressed | 5.91 GB | 4.68 GB | **−1.23 GB (−21 %)** |

The build row is the one that matters: on a runner whose store is cold and
whose caches do not cover a path, that path is *compiled*, not downloaded.
The 14 that remain are leftovers the closure still touches through other
roots (`cabal-install`, `ghcid`, `hackage-security`, two `tar` libraries, two
`setup` shims and the shell derivations themselves) — small, and a natural
next target rather than something this change regresses.

This only affects `devShells`. `shellFor` is a separate call from the
`cabalProject'` that `packages` and `checks` use. It is *not* verified by
comparing `.drvPath`, because any edit to `flake.nix` perturbs every
derivation through the source-tree hash — an earlier draft of this document
claimed "byte-identical drvPaths" and that was wrong. The structural check
instead: with the flag on and off, the package derivation's only differing
arguments below `seal-harness-src` are the source hash, the `out`/`data`/
`buildInputs` paths derived from it, and `SEAL_GIT_COMMIT` (which differs
because a stashed tree is a clean tree). No build input changes.

## 3. The finding that matters more than the trim: the shell is never rooted

The three steps are:

```yaml
- name: Populate Nix store with dependencies
  run: nix develop --command true
- name: Save Nix store cache
  uses: nix-community/cache-nix-action/save@v7
  with:
    gc-max-store-size-linux: 5G
```

`cache-nix-action` runs `nix store gc --max 5G` before saving. GC deletes
everything that is not reachable from a **GC root**. `nix develop --command
true` leaves **no root**: it evaluates the shell, builds the closure, starts a
shell and exits. Nothing symlinks the shell output into `gcroots`, and no
`nix build --out-link` was run.

So the save step GCs the entire dev shell and saves a cache that does not
contain it. The next run's "Populate Nix store" step re-downloads 597 MB from
a cold store, and the restore step's 50 s / 204 s restores something else
(compilation inputs the later build steps produced, which *are* rooted through
`./result`).

**Caveat on how strong this claim is.** The save step only collects when the
store is over the cap (`nix store gc --max 5G`). Right after the populate step
the store holds roughly the shell closure — 5.91 GB before §2, 4.68 GB after —
so before §2 it *is* over the cap and GC collects the unrooted shell; after §2
it is under it and nothing is collected. Either way the shell is unrooted, so
whether it lands in the cache depends on the cap rather than on intent. That
is the actual defect: the cache contents are a side effect of a size threshold.

Measured on this machine, isolated to a scratch store so nothing in the real
store was touched:

| experiment | result |
|---|---|
| `nix develop --command true` (scratch flake) — then is the shell output rooted? | **no root** (`nix-store -q --roots` empty; nothing in `gcroots/auto` names it) |
| a path in a store that is **unrooted**, then `nix store gc` | **collected** |
| the same path after `--add-root`, then `nix store gc` | **survives** |
| `nix build .#devShells… --out-link X` — is it rooted? | **yes** (`X -> …-nix-shell`, registered) |
| does rooting the shell output root its inputs? | **yes** — the output's closure contains the `buildInputs` |

That last row is what makes a fix possible: the shell's output is a
manifest of its `buildInputs`, so one root on the output keeps the toolchain.

**Shipped fix (commit 2):** build the shell so it leaves a root, and root it
outside the workspace so it does not show up as an untracked file. The
committed version additionally keeps a `nix develop --command true` afterwards
(that is what exercises the shellHook, and it is nearly free once the closure
above is realised); the essential part is:

```yaml
- name: Populate Nix store with dependencies
  run: |
    mkdir -p "$RUNNER_TEMP/nix-roots"
    nix build --out-link "$RUNNER_TEMP/nix-roots/dev-shell" \
      --print-build-logs .#devShells.${{ inputs.system }}.default
```

so that the shell's presence in the cache stops depending on whether the store
happens to be under `gc-max-store-size`. With §2 applied the Linux closure is
**4.68 GB**, which fits under the existing **5G** cap — but the cap is a size
threshold, not a guarantee, and macOS (also capped at 5G) has a different
closure. Rooting makes it explicit.

**This is the part I could not measure in CI.** I cannot run the gate here,
and I cannot reproduce a cold `macos-latest` runner. The reasoning above is
from the action's documented behaviour (`nix store gc --max` runs before save;
"garbage collection by default evicts flake inputs" is a documented
limitation) plus the store experiment in the table — not from a green run.
**If it is right**, a cache hit makes the populate step a no-op. **If it is
wrong**, the cost is a larger cache and a slower restore on the first run
after it lands, and everything else still works. That asymmetry is why it is a
separate commit that can be dropped.

## 4. Defect (a): the monolithic key

`primary-key: nix-${{ runner.os }}-${{ hashFiles('flake.lock') }}`.

Two things follow from the docs rather than from guesswork:

- **`restore-prefixes-first-match: nix-${{ runner.os }}-` already rescues a
  miss.** On a `flake.lock` change the primary key misses, and the action
  restores the most recent cache with that prefix — so the run after an input
  bump is *not* a cold start, it re-downloads only what the bump changed. The
  key is coarser than ideal, but the plan's "any `flake.lock` change
  invalidates the entire 5 GB cache and re-pays all of it" is only true of the
  *save*, not of the restore.
- **cache-nix-action v7 has no `additional-key` input.** The multi-cache
  mechanism is `restore-prefixes-all-matches`, which unions every matching
  cache. Splitting into a toolchain key and a rest key is possible, and would
  let a `flake.lock` bump for an unused input reuse the toolchain bucket.

I did not implement the split, for a measured reason: **it interacts with the
GC bug.** Two caches saved from the same job would each be GC'd under the same
`gc-max-store-size`, and until §3 is fixed there is nothing durable to put in
either of them. Splitting an empty cache produces two empty caches. Recommended
order: land §3, confirm from a run's logs that the dev shell is actually in
the cache (the save step's size will jump), *then* split the key.

One thing to avoid: making the key depend on the evaluated shell's
`.drvPath` would be the most precise key available, but it costs a flake
evaluation before the restore step can run — measured at **13.5 s warm** here,
per run, on both platforms, to save at most one re-download. Not worth it.

## 5. Defect (b): the S3 push

`Push to S3 Nix cache` pushes `nix-store -qR ./result` plus
`nix-store -qR` of the dev shell. It does **not** push `.#checks`, nor the
`nix build` inputs the dev shell lacks.

The measurement above says this matters less than the plan hoped, for the
current gate, but it is not nothing: 213 of the 472 derivations in the shell
closure can not be substituted today, and 186 of those are the `-haddock`
derivations §2 removes. After §2 the residue is **14** — so the S3 push's
omissions stopped being the dominant cost once the docs were gone.

What the push *should* cover, and does not, is `.#checks`. That is the
derivation item 1 is about to make the expensive one, and it is exactly the
one the cache we own never receives.

Pushing `.#checks` becomes worth doing once item 1 lands (the test suite as a
`.#checks` derivation). I did not change this: it cannot be measured here
(the push needs secrets this machine does not have), and adding paths to it
only makes the push step longer, which is a cost without a demonstrated
saving. Left as a follow-up tied to item 1.

## 6. Honest accounting

**Measured here** (x86_64-linux, mentat, 8 vCPU, Nix 2.31.3, a store that was
partly but not fully warm):
- the closure's composition, per-output substitutability, download and
  on-disk size, before and after §2;
- the GC-root behaviour in §3, in an isolated scratch store;
- the flake evaluation cost quoted in §4;
- a single-nar download rate of **16.2 MB/s** (214 MB in 13.2 s from the S3
  cache), which is *this machine's* link and says nothing about a runner.

**Not measured, and not extrapolated:**
- **Any end-to-end timing of the populate step.** As an unprivileged user on
  this machine the Nix daemon discards binary-cache signatures
  (`require-sigs` and `trusted-public-keys` are restricted settings), so every
  path would be *compiled* — GHC from source, hours — instead of substituted.
  A `nix develop --command true` here is therefore not a slow CI run, it is a
  different operation, and reporting its duration would be misleading. I did
  not run it to completion.
- **`macos-latest`.** The 984 s figure is the plan's CI median; I have no
  macOS machine and did not convert Linux numbers into macOS ones. The macOS
  closure will shrink by the same *composition* (the doc outputs and Hoogle
  are platform-independent) but the seconds saved are unknown, and macOS is
  where the win would matter most.
- **Whether §3 is correct in CI.** Argued from documented action behaviour
  and a store experiment, not from a green run. It is the highest-value change
  here and the least certain; it is a separate commit for that reason.

**What I would check on the first run after this lands:** the save step's
reported cache size (it should jump from near-nothing to ~4.7 GB), and the
populate step's duration on the *second* run (it should be a no-op). If the
size does not jump, §3's premise is wrong and commit 2 should be reverted
rather than debugged in place.

## 7. Before / after, and the 60 s target

| store-population cost | before | after |
|---|---:|---:|
| derivations to realise | 472 | 249 (−47 %) |
| of those, need compiling | **213** | **14 (−93 %)** |
| compressed download | 597 MB | 472 MB (−21 %) |
| on-disk closure | 5.91 GB | 4.68 GB (−21 %) |
| is the shell in the saved cache? | depends on the 5G GC cap (unrooted) | **yes, by construction** (rooted) |
| measured wall time, Linux | **not measured** | **not measured** |
| measured wall time, macOS | **not measured** | **not measured** |

The plan's target for this step is **≤ 60 s on a cache hit**. I am not
claiming that. What the change buys, in the order the evidence supports it:

1. **93 % less compilation in this step.** This is the largest and best
   measured effect: 199 of the 213 derivations that had to be built here are
   documentation outputs, and they are now out of the closure entirely.
2. **The shell can actually be cached** (§3), which is the difference between
   paying (1) every run and paying it once per `flake.lock` state.
3. 21 % less to download and store, which helps the restore step's 50 s /
   204 s and the save step's budget as well.

If (2) is right, a cache *hit* should be a no-op and the step's cost collapses
to the restore step's, which is already 50 s on Linux — plausibly inside the
60 s target there, and plausibly not on macOS at 204 s. That is a prediction,
not a measurement, and it is the first thing to check on a real run.
