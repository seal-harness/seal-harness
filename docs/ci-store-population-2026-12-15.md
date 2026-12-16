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
cache, so the per-output check matters. Measured per output (1 313 outputs),
against all three caches Nix would consult:

| caches counted as trustworthy | fully substitutable | built |
|---|---:|---:|
| our S3 bucket only | 201 | 271 |
| S3 + `cache.nixos.org` | 201 | 271 |
| S3 + `cache.nixos.org` + `cache.iog.io` | **259** | **213** |

Two facts fall out of that table, and they matter more than the total:

- **`cache.nixos.org` contributes nothing to the *dev shell*.** None of the
  1 313 outputs is served by it (control: a `bash` from the default pin *is*
  fetched from it, so this is the closure, not the probe). Scope matters:
  the same cache serves **37 of 40** sampled outputs of the *`nix build`
  closure*. So nixos.org is healthy and useful — it simply does not carry the
  haskell.nix dev-shell toolchain.
- **`cache.iog.io` is worth 58 derivations** — and, per §1a, may not be
  trusted by CI.

  The pinned `nixpkgs-unstable` runs ahead of the official cache's build
  coverage for the shell's tool set, and the Hackage `-haddock` tree is not in
  it at all.

**213 still have to be built**, i.e. 45 % of the closure is compiled on a
store that has neither cache. That is not "download only", and it is a major
contributor to the 383 s / 984 s.

**186 of those 213 are `-haddock` documentation derivations**, plus Hoogle
itself and its index — so §2 removes the bulk of the compilation, not just
some download.

### 1a. `cache.iog.io` is very likely not trusted by CI, by key **name**

`flake.nix` declares:

```nix
extra-trusted-public-keys = [ "hydra.iohk.io:f/Ea+s+dFdN+3Y/G+FDgSq+a5NEWhJGzdjvKNGv0/EQ=" ... ];
```

but `cache.iog.io` signs its narinfos under the key name **`cache.iog.io`**.
Sampled 135 signed narinfos from the closure: all 135 use `cache.iog.io`; none
use `hydra.iohk.io`. Nix matches `trusted-public-keys` *by name* — a signature
whose name is not in the list "is not signed by any of the keys in
`trusted-public-keys`", which is the documented failure mode and the exact
warning reported by other consumers of this cache.

So CI, running as a trusted user with `accept-flake-config = true`, plausibly
rejects every `cache.iog.io` substitution and builds those 58 derivations from
source.

**Not proven here.** As an unprivileged user I cannot set
`trusted-public-keys`, so I could not run the trust decision end to end. The
evidence is: the key names in the narinfos (measured), the trust-by-name rule
(documented), and prior reports of this cache failing exactly this way. The
one-line check on a CI run is whether the log contains
`not signed by any of the keys in 'trusted-public-keys'` while populating.

**Caveat on the fix.** Re-declaring the same base64 bytes under the name
`cache.iog.io` *does not verify* against today's signatures (checked
cryptographically), so that edit alone is not enough. Either
`hydra.iohk.io:f/Ea+…` is still the right line and iog accepts signatures under
both names for the paths we need, or the key material has rotated and the
currently-published `cache.iog.io` key must be used. I could not settle which
from here, so I did not change it.

Two consequences worth stating, because they shaped what follows:

- **`cache.iog.io` alone is not enough.** Our S3 bucket is what lifts
  substitutability from 168 to 259 — it covers the Hackage library set the
  pinned `nixpkgs` does not. The `nixConfig.extra-substituters` list needs
  both. Do not "simplify" it to one.
- **`NarSize` is uncompressed.** Quoting 7.6 GB (or 5.91 GB) as "what has to
  be downloaded" overstates the transfer by ~10×; the actual compressed
  download is 597 MB. The 5.91 GB is what lands in the store, which matters
  for the *cache save* budget, not for the download.

### 1b. Is our S3 cache actually usable by CI? Yes, and it carries the GHC

This is the load-bearing trust question: if the S3 bucket were rejected, GHC
would be built from source, which is hours on a 3-vCPU runner, not 984 s. It
is not rejected. Two independent checks:

1. **The signature verifies cryptographically.** The S3 narinfo for a path in
   our closure carries `Sig: seal-harness-cache-1:...`, and that Ed25519
   signature verifies against the exact key `flake.nix` declares. Verified
   with an independent implementation, with a control against
   `cache.nixos.org`'s well-known key to prove the verifier itself is right.
2. **It is the only cache carrying part of the compiler we use.** The
   `ghc-9.12.4` output in `buildInputs` (`vqn65...`) is on our S3 bucket and on
   `cache.iog.io`; the other GHC instance's `-generated` and `-doc` outputs are
   *not* on S3. So a working population step is already consuming S3 paths.

**The 984 s macOS figure is itself evidence this works.** A rejected
substituter would mean compiling GHC, which is hours; 984 s is the wrong order
of magnitude for that and the right order for downloading a closure. That is
inference, not measurement, but it is the reason to believe the S3 read path
is fine and to spend effort elsewhere.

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
| **must be built — iog trusted** | **213** | **14** | **−199 (−93 %)** |
| **must be built — iog rejected (§1a)** | **271** | **60** | **−211 (−78 %)** |
| `-haddock` outputs | 186 | 0 | −186 |
| download, compressed | 597 MB | 472 MB | **−125 MB (−21 %)** |
| on disk, uncompressed | 5.91 GB | 4.68 GB | **−1.23 GB (−21 %)** |

Two rows, because the honest answer depends on whether `cache.iog.io` is
usable (§1a). **The change helps either way, and helps more if it is not.**
Without iog, 60 derivations are still built after the change — a real
remaining cost, and the target of an iog key fix rather than of this commit.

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

### 2a. The `ghc912` / `ghc9122` contradiction: `ghc912` is the better name

`flake.nix` contradicts itself. Line 12 says:

> `ghc9122` is prebuilt and cached there [cache.iog.io]

while line 104 says:

> The bare "ghc912" alias resolved to an uncached GHC, forcing a source build

and the code uses `compiler-nix-name = "ghc912"`. One of the two comments is
stale. Measured, they resolve differently:

| `compiler-nix-name` | GHC | closure size | GHC output: iog / nixos / S3 |
|---|---|---:|---|
| `ghc912` (what the code uses) | 9.12.4 | 249 drvs | **hit** / miss / **hit** |
| `ghc9122` | 9.12.2 | 270 drvs | **hit** / miss / **miss** |

One subtlety worth recording, because a review exchange turned on it: a GHC
appears **twice** in a haskell.nix closure, as two derivations with different
hashes. For `ghc912` they are `6z338c…` and `cfj17j…`, and they have
*different* cache coverage:

| GHC output | served by |
|---|---|
| `vqn65…-ghc-9.12.4` (the one in `buildInputs`) | cache.iog.io **and** our S3 |
| `g9ah2…-ghc-9.12.4-doc` | cache.iog.io **and** our S3 |
| `qz7qz…-ghc-9.12.4` (the other instance) | cache.iog.io only |
| `7sy6v…-ghc-9.12.4-generated` | cache.iog.io only |

So "is GHC cached?" has no single answer; it depends which instance you probe.
A measurement on a different pin sees a different `ghc-9.12.4.drv` hash with
different coverage, which is why two people probing "GHC" can legitimately
disagree. The rows above are for *this* `flake.lock`.

**The `ghc9122` experiment, run rather than reasoned about.** narinfo codes for
each compiler's core output, body-checked (a `200` alone was not trusted,
see §6):

| `compiler-nix-name` | GHC | closure | core output: iog / nixos / our S3 |
|---|---|---:|---|
| `ghc912` (current) | 9.12.4 | 249 drvs | **200** / 404 / **200** |
| `ghc9122` | 9.12.2 | 270 drvs | **200** / 404 / **404** |

and the closure end to end, as derivations that must be *built*:

| `compiler-nix-name` | drvs | S3 only | S3+nixos | S3+nixos+iog |
|---|---:|---:|---:|---:|
| `ghc912` (current) | 249 | 60 | 60 | **14** |
| `ghc9122` | 270 | **270** | **270** | 85 |

`ghc9122` is strictly worse: 21 more derivations, and if iog is untrusted,
*nothing* is substitutable for it, because its GHC is absent from our S3
bucket while `ghc912`'s core output is present. The experiment settles against
what the line-12 comment implies.

**How the name resolves, which the comment obscures.** `ghc912` is a real
nixpkgs attr, not a haskell.nix-only alias, and in nixpkgs `ghc912` and
`ghc9122` are the *same* compiler (9.12.2). haskell.nix resolves `ghc912` to
9.12.4. So the bare name is not uncached by construction; the two comments
disagree about two different compilers that share a prefix. Reading
`pkgs.haskell.compiler.ghc912.version` does not predict what haskell.nix uses.

**Conclusion: keep `ghc912`; fix the line-12 comment.** I did not change the
comment in this branch, because it is a one-line cosmetic fix that would
re-derive every store path for a sentence — worth folding into whichever
commit next touches `flake.nix` for real.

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

### 3a. The cap arithmetic, and a limit that raising the cap cannot fix

`gc-max-store-size: 5G` is 5 x 2^30 = 5,368,709,120 bytes (the action's own
docs define the suffix). Against the measured closure:

**Two measures of "the closure size", and both agree it does not fit.** Sum
of `NarSize` is what a cache stores; `du -sb` on a real path runs ~33 % higher
because NAR padding and directory entries become real blocks on disk.
Measured on one GHC: `du` 2,702,089,122 vs `NarSize` 2,031,173,592 (x1.33).

| measure | with docs | without docs | vs 5 GiB cap |
|---|---:|---:|---|
| sum of `NarSize` (cache's own accounting) | 5.77 GiB | 4.57 GiB | 5.77 **over** / 4.57 fits |
| on-disk (`du`, x1.33) | **7.68 GiB** | 6.06 GiB | **both over** |
| GitHub 10 GB repo, both platforms, on-disk | **15.36 GiB** | 12.1 GiB | **over** |

A 7.6 GB figure quoted elsewhere reconciles exactly with the on-disk row, and
a 5.9 GB figure with the `NarSize` row. **Answer to "can the cap hold the
closure": no, on either measure, and no after §2 on the on-disk measure
either.** So the cap must rise *or* the closure must shrink a lot more than
§2 manages; §2 alone is not sufficient, which is a correction to what this
document said before.

| | bytes | GiB | vs 5 GiB cap |
|---|---:|---:|---|
| closure **with** docs (§2 before) | 6,200,649,318 | 5.77 | **over by 832 MB** |
| closure **without** docs (§2 after) | 4,905,972,531 | 4.57 | under by 463 MB |

So before §2 the closure did not fit the cap at all. But the more important
number is GitHub's own limit: **10 GB of cache per repository, LRU-evicted**
(stated in the action's README). Two platforms, one closure each:

| | per platform | both platforms | vs 10 GB repo limit |
|---|---:|---:|---|
| with docs | 5.77 GiB | **11.55 GiB** | **over** |
| without docs | 4.57 GiB | **9.14 GiB** | fits |

**This is the strongest argument for §2, and it is one that raising the cap
cannot make.** Taking docs out of the closure does not merely shrink one
cache; it is what lets *both* platforms' caches co-exist under the repo limit
at all. A bigger `gc-max-store-size` would make each cache hold more and push
the pair further past 10 GB, evicting the other platform's cache, which is the
reverse of the intent. If the cap is raised, it should be raised *after* §2
and with the 10 GB total in mind, not independently of it.

On GC semantics: `nix store gc --max n` stops after freeing `n` bytes
(`--help`), and the collector chooses victims by unrootedness and age, not by
usefulness. That is precisely why the fix is to *root* the shell (§3) rather
than to reason about what GC will pick.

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

**Measured: is the push enough for a later run?** Partly, and the gap is a
category error rather than a missing list.

- `nix-store -qR ./result` is the **runtime** closure of the binary. GHC is a
  *build* input, so it is not in it — nor are `cabal-install`, `hlint`, or any
  other tool. Of the 196 derivations the Build step must realise, 185 are also
  in the dev-shell closure, so the push's second half covers the toolchain
  *provided* it runs after the tools are realised.
- Only **11** derivations are in the build closure but not the shell closure,
  and all 11 are this project's own packages (`seal-harness-lib-*`,
  `openapi-hs`, `trasa-*`, `topaz`, `quantification`, `openai`, the exe).
  Those *are* covered by `nix-store -qR ./result`, being linked into it.
- **For the Build step the push is therefore adequate.** What it cannot cover
  is the shell half when the toolchain was never rooted: §3's bug. The push
  re-lists paths that the save step may already have GC'd, so the two sections
  are the same defect seen from opposite ends.
- **What is genuinely missing is `.#checks`** — not because the list is wrong,
  but because nothing builds it before the push on the current gate.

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
- the signature **key names** in `cache.iog.io` narinfos (135/135 sample) and
  the S3 bucket's signature verified cryptographically against the key
  `flake.nix` declares — the S3 bucket is correctly trusted, only iog's name
  is in doubt (§1a).
- `compiler-nix-name` resolution and cache status for both `ghc912` and
  `ghc9122` (§2a).

**Machine state, stated because it affects any timing.** Load average was
**8.98** at the start of this work and **6.56** during it, with an external
`hadrian`/GHC build running under a different uid. **No timing figure in this
document was collected under that load** — there are none. Any end-to-end
number has to come from CI.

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
- **Whether §1a's key-name mismatch actually blocks substitution in CI.**
  I could not exercise Nix's trust decision as an unprivileged user, and
  re-declaring the published bytes under the name `cache.iog.io` did not
  verify, so the correct key line is itself unknown to me.

**What I would check on the first run after this lands:** the save step's
reported cache size (it should jump from near-nothing to ~4.7 GB), and the
populate step's duration on the *second* run (it should be a no-op). If the
size does not jump, §3's premise is wrong and commit 2 should be reverted
rather than debugged in place.

## 7. Before / after, and the 60 s target

| store-population cost | before | after |
|---|---:|---:|
| derivations to realise | 472 | 249 (−47 %) |
| need compiling, if iog is trusted | **213** | **14 (−93 %)** |
| need compiling, if iog is rejected | **271** | **60 (−78 %)** |
| compressed download | 597 MB | 472 MB (−21 %) |
| on-disk closure | 5.91 GB | 4.68 GB (−21 %) |
| is the shell in the saved cache? | depends on the 5G GC cap (unrooted) | **yes, by construction** (rooted) |
| measured wall time, Linux | **not measured** | **not measured** |
| measured wall time, macOS | **not measured** | **not measured** |

The plan's target for this step is **≤ 60 s on a cache hit**. I am not
claiming that. What the change buys, in the order the evidence supports it:

1. **78–93 % less compilation in this step**, depending on §1a. This is the
   largest and best measured effect: of the derivations that had to be built,
   186 were `-haddock` documentation outputs plus Hoogle, and they are now out
   of the closure entirely.
2. **The shell can actually be cached** (§3), which is the difference between
   paying (1) every run and paying it once per `flake.lock` state.
3. 21 % less to download and store, which helps the restore step's 50 s /
   204 s and the save step's budget as well.

**Where the remaining cost is, in priority order** (this is the honest
summary, and it is a different ranking from the one this document opened
with):

1. **Whether `cache.iog.io` is trusted (§1a).** Worth 58 of the remaining 60
   builds. Not proven; a one-line check on a CI log settles it. This is
   first because it is cheap to check and large if true.
2. **The 5 GiB cap and GitHub's 10 GB repo limit (§3a).** Rooting the shell
   (§3) plus dropping docs (§2) is what makes a cache *hittable* at all. Note
   the direction: the win here is **not** raising the cap, it is making the
   closure small enough that both platforms fit under 10 GB.
3. **The monolithic key (§4).** Real, but `restore-prefixes-first-match`
   already softens it, and it cannot pay until (2) is fixed.
4. **A mis-pinned GHC name (§2a).** Investigated and **dismissed**:
   `ghc912` is the better of the two, and switching would cost 270
   derivations with none substitutable.

If (2) is right, a cache *hit* should be a no-op and the step's cost collapses
to the restore step's, which is already 50 s on Linux — plausibly inside the
60 s target there, and plausibly not on macOS at 204 s. That is a prediction,
not a measurement, and it is the first thing to check on a real run.
