# Learnings — a configurable static site preview port (`[gateway] preview_port`)

**Issue** #491 (follow-on: this PR) · **PR** #511 · **Branch** `feat/site-preview-port` · **Date** 2027-01-01

The preview origin's listener port becomes configurable (`preview_port`, default
gateway `port` + 1, OS fallback), so a firewall can open one known port for
*Open in new tab*.

## 1. Measure the library before believing a "fabricated API" finding — and before writing the call

- **Design gate Feasibility called `Toml.matchText`/`matchInteger`/`matchDouble`
  "fabricated"** (a blocker). They exist — verified in one `ghc -e ':t'` call.
  The reviewer was half right: the design said `matchInt` (wrong spelling); the
  real name is `matchInteger`. Rebut with a measurement, correct the spelling.
- **The decode refusal cannot be a codec-level check.** Measured:
  `Toml.dioptional (Toml.integer "preview_port")` decodes `"8444"` (quoted),
  `8444.5` (float) **and** a failing `Toml.validate` all to `Success Nothing` —
  indistinguishable from absent. So the refusal must walk the AST
  (`Toml.tomlPairs`/`Toml.tomlTables`, the `Config/File.hs:340-373`
  `contextSectionMalformed` shape), classifying each `AnyValue` by constructor.
  And the guard must be `all isWhole`, not `any isWhole`: a document with a
  whole bare `preview_port` **and** an unparsable `[gateway] preview_port` must
  still refuse — the round-1 adversarial reviewer caught that one.
- **`IOErrorType` has no `NoAddress` constructor** (verified: 19 constructors,
  `UnsupportedOperation` is the one a non-local host gives). The design's class
  mapping was wrong until measured.

## 2. The preview fork runs *before* the gateway binds — so the preview can steal its port

`runPreviewOrigin` is forked at `Serve.hs:1069-1074`; `runGateway` binds at
`:1077`. With a port 0 fallback the OS could hand the preview listener the
gateway's own port and `runGateway` would then fail to bind. The invariant is
`pbPort /= gcPort` (an `avoid` parameter to `previewOriginPlan`, bounded retry
on the `0` entry → `PreviewAvoided`). A pinned `preview_port == port` is refused
at boot, so a pinned plan can never equal `avoid` — but the `Right`-with-`avoid`
arm is still spelled out (close + `PreviewBindFailed BindOtherFailure p`) so the
function is total on the invariant. **When a listener is forked before another
binds, pass the other's address as an invariant, not a comment.**

## 3. An injected seam turns an untestable fallback arm into a deterministic test

The default-port fallback (port + 1 taken → OS port) could not be tested with
real sockets in a portable way (`192.0.2.1` fails for port 0 too; a privileged
port is root-dependent). `previewOriginPlan :: BindAttempt -> [Int] -> Int -> …`
takes the bind attempt as a function, so every arm — fall-through, pinned stop,
avoid-retry-then-succeed, `PreviewAvoided` after 3 attempts, last-failure report
— is a fake-attempt case. **The retry bound is 3 attempts total** (counter 2):
the first version gave 4 (a counter `3` plus the retry), caught by counting the
attempts in the test.

## 4. The gate keeps finding test weaknesses, in the same three shapes

Every adversarial round after the first produced only *test* defects:
- **A needle that matches the wrong place.** `ServeWiringSpec`'s `lineOf` scans
  import lines too, so `lineOf "previewPortConfigError"` matched the import at
  `:121` and passed with the boot check absent. Argument-bearing needles
  (`previewPortConfigError gwCfgAccess`, `legacyPreviewPortError ` with a
  trailing space) cannot be satisfied by an import — the file's own precedent.
- **A tautology.** `base \`shouldSatisfy\` T.isSuffixOf (":" <> portText)` where
  `portText` was read from `base` — always true. And a refusal test whose only
  needle (`"8444"`) is satisfied by the message's own `got "8444"`.
- **A test that exits before the code it claims to cover.** The `PreviewAvoided`
  test fed plan `[8444, 0]` a fake returning the gateway port *for any p*, so it
  exited on the first attempt; deleting the retry loop left it green. Fix:
  count the attempts (`n shouldBe 3`) and drive the `0` entry.
- **A "fallback" test that never fell back**: `setPreviewOriginBase h
  "http://127.0.0.1:51837"` is a literal, not a bind. Occupying `gcPort + 1` and
  binding for real, then asserting the mint's `url` carries the bound port, is
  what makes it fail when the fallback arm is deleted (mutation check run).

## 5. WAI's `setRequestBodyChunks` reader must return EOF

`setRequestBodyChunks (pure bytes)` loops forever (`collectBody` reads until an
empty chunk). A one-shot reader must flip a ref and return `BS.empty` on the
second call — the existing `postMint` helper in `ApiFilesSiteSpec` does this;
copy that shape rather than `pure bytes`. The symptom is a test that hangs, not
one that fails.

## 6. A `-Werror` field addition is a compile wall — plan the arity list precisely

Adding `gcPreviewPort` / `pgcPreviewPort` to `GatewayConfig` /
`PartialGatewayConfig` breaks every record literal **and both positional
constructors** (`test/Seal/Command/AccessControlSpec.hs` at `:262` and `:289`)
under `-Werror`. The plan named all of them; the single-commit WU-1 landed
them together. `Security.hs` also needed `{-# LANGUAGE GADTs #-}` for the
`Toml.AnyValue` GADT match (`-Wgadt-mono-local-binds` is a hard error under the
strict flags).

## 7. Environment: the AppleDouble `._*` files break cabal, and the USB drive can vanish

- The workdir arrived with **2327 AppleDouble `._*` files** (from the exFAT
  image) — `cabal` saw "Multiple cabal files found: seal-harness.cabal,
  ._seal-harness.cabal" and refused to build. `find . -name '._*' -delete` before
  building; `git add` a directory picks them up again, so add files explicitly.
- Mid-WU-2 the **USB drive holding the workdir** went into `Input/output error`
  (`diskutil info` showed 0 B total/free). Everything pushed survived (branch
  on GitHub), and the uncommitted edits survived re-plug (the volume was back as
  `disk4s1`). Recovery: verify `git log`, re-run the build, re-run the focused
  suite, then continue. **Commit often and push; the drive is not durable.**
