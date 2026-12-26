# Static site preview in the file explorer — Learnings

**Issue** #491 · **PR** #492 · **Branch** `web/static-site-preview` · **Date** 2026-12-25

Preview a folder of static files as a website in the Files page, with no
server started on the machine holding them.

## 1. "Adversarial review" finds things a green build cannot — and the tests are usually the defect

Every unit passed `make check` and all 15 review rounds still turned up
blocking defects. The pattern, 3 units running: **the implementation was
nearly always right; the TEST agreed with it instead of pinning it.**

- `siteMessagePage`'s `--muted` token was missing AND untested: deleting the
  whole `<style>` block left all 50 examples green.
- The `nosniff` meta was asserted by attribute NAME
  (`http-equiv="x-content-type-options"`) — a meta saying
  `content="text/html"` passed, which is exactly the sniffing risk the tag
  exists to prevent.
- The `checkBlockedPath` → message-page mapping had *zero* coverage: the
  `.env` case was rejected earlier by `siteRelPath`, and the workdirs-exemption
  case requested the BARE ROOT, which short-circuits to a 301 before any
  filesystem call.
- The e2e "Done restores the pane" case asserted the Folder region was
  visible — tautologically true while the preview is open (`app.css` hides
  `.list` only under `.is-slim`, and the test viewport is 1280 wide).
- The e2e "no script runs" case navigated the TOP-LEVEL page (testing the
  response CSP) instead of the iframe (testing the sandbox attribute).
- The e2e "iframe sandbox binds" case polled a *negative* result
  immediately after setting `src`, so it read the pre-navigation document
  and passed without ever loading the no-CSP page; it now waits for
  `#swagger-ui` (markup only the no-CSP page has) first.

**Method that works, used on every fix: mutate the implementation and watch
the new test fail.** E.g. removing `sandbox="allow-same-origin"` from
`SitePreview.tsx` must turn the sandbox case red — verified before committing.

## 2. A "vacuous absence assertion" is the commonest test defect shape

An assertion that something is ABSENT (`shouldNotSatisfy`, `not.toContain`,
`toBeNull`) passes against the empty string, the null render, the stub. In
the RED commit of each unit, exactly the absence assertions "passed" against
the deliberate wrong stub — which is why the POSITIVE cases are the ones
that matter. Count them separately in a RED report.

## 3. `wai` decodes `%2F` inside a path segment; `rawPathInfo` differs; measure before designing

- `decodePathSegments "/api/files/site/%2Fsrv%2Fwww/index.html"` →
  `["api","files","site","/srv/www","index.html"]` — one segment, decoded.
  So a URL-path-mounted site root works, and `siteRelPath` must refuse any
  segment containing `/` (a `%2F`-encoded slash arrives as one segment).
- `about/` arrives as `[..., "about", ""]` — a trailing `""` that the caller
  must consume BEFORE `siteRelPath` (which drops `""`).
- A document served at the bare root `/api/files/site/<root>` resolves
  `style.css` to `/api/files/site/style.css`, outside the site. Hence the
  bare root **301s to `<root>/`** and the pane opens at `<root>/index.html`.
- `urlEncode True` (http-types) escapes more than JS `encodeURIComponent`
  (`'()*` too). Both are safe for path segments; don't assume byte-identical.

## 4. Confinement = canonical EQUALITY, not a prefix test

`feCanonicalize candidate == canonRoot </> rel` is what refuses a symlink
(in-root AND escaping): an in-root link canonicalises to its target, which
equals the candidate only if the target is the same path. A prefix test
alone lets an in-root symlink through. Run the check BEFORE the stat/read so
a symlink to a directory is a refusal, not a 301.

Also: canonicalise the ROOT once (`feCanonicalize`), not just the candidate —
`/tmp` is a symlink on macOS, so a raw `root </> rel` never equals the
canonical candidate.

## 5. `shadows` for a variable-length (`Rest`) route segment

A `Rest` segment matches ZERO or more, so the length-exact `shadows` breaks:
`length cand >= length pat - 1 && zipWith accepts (init pat) cand`. The
reverse direction (a `Rest`-ended CANDIDATE) is shadowed by an exact arm only
when `length cand <= length pat` and pointwise accepts. Two arms both ending
in `Rest`: the earlier shadows the later only when its leading run is no
LONGER (`length patLead <= length candLead`), else the shorter paths remain
served by the later arm. All three branches need a test; the (Just, Just)
one was a latent false alarm with no route hitting it.

## 6. `Data.List.unsnoc` needs base >= 4.20 — the repo declares `>= 4.18`

`seal-harness.cabal` bounds `base >= 4.18 && < 5`, and the toolchain is GHC
9.12. Using `Data.List.unsnoc` in a new module silently raised the real
floor. Review caught it. Write a total local helper (`reverse` + case) or
check the cabal bound first. `Data.Text.unsnoc`/`Data.ByteString.unsnoc` are
fine (text/bytestring bounds).

## 7. Frontend: derive, don't reset in an effect

`oxlint`'s `react(set-state-in-effect)` rejects `useEffect(() => setX(...))`.
The folder-change transition was DERIVED at render instead:
`if (shownFolder !== folder.path) { setShownFolder(...); setSite(IDLE) }`.
A derived `folder.path === site.root` alone was NOT enough — navigating
away and BACK to the same folder reopened the preview without a press,
because `folder.path` returns to the same value while loading. Comparing the
PREVIOUS path (`shownFolder`) is what makes it a transition.

## 8. Frontend focus in a slim window: after the swap, not in the handler

`Done` putting focus back on the Preview site button in a slim window must
run AFTER React swaps `is-editor` → `is-list` (the button is `display:none`
in the editor step and cannot take focus). Do it in an effect keyed on the
preview closing, not synchronously in the click handler. jsdom ignores CSS, so
no unit test can catch the ordering — argued in the code, pinned only in wide.

## 9. E2E: worker-scoped fixtures cannot be `test.use`d in a describe group

`test.use({ fileExplorerEnabled: false })` inside `test.describe` throws
"forces a new worker". Either a top-level `test.use` (whole file) or a spec
of its own. Same reason `26-access-setup.spec.ts` exists.

## 10. `nix develop` state is not sticky across a session

After a `git checkout` of the base tree, the shell's PATH lost the dev-shell
node (dropped to v22), and `oxlint -c oxlint.config.ts` failed on its own TS
config (needs Node >= 22.18). Re-enter with `nix develop --command bash -lc
'...'` whenever tool versions look wrong.
