# Static site preview — Design Review Gate, round 3

**Design**: `docs/superpowers/specs/2026-12-22-file-explorer-static-site-preview-design.md` (revised for round 2)
**Requirements**: `docs/superpowers/requirements/2026-12-22-file-explorer-static-site-preview-requirements.md` (FROZEN)
**Round 1**: `2026-12-22-file-explorer-static-site-preview-gate-round1.md`
**Round 2**: `2026-12-22-file-explorer-static-site-preview-gate-round2.md`

**Verdict: NOT PASSED — four of five returned CHANGES REQUIRED; the Product Manager timed out.**

| Reviewer | Verdict | Findings |
|---|---|---|
| Architect | CHANGES REQUIRED | 4 |
| Security Design | CHANGES REQUIRED | 7 |
| Product Manager | **timeout** (1200 s) | — |
| Designer | CHANGES REQUIRED | 5 (Basis: prose) |
| CTO | CHANGES REQUIRED | 5 |

**Merged: IN SCOPE 13, PRE-EXISTING 0, CONSTRAINT CORRECTION 0, NEW REQUIREMENT 0.**

## Shape of round 3

The architecture held a second time — the CTO answered "is there a smaller
change?" with **no**, and every reviewer re-verified the round-2 fixes against
source (the `ORIGIN = new URL(location.href).origin` in-site test, `rootNav`,
the local arm's `isDirectory`, the 301's `rawPathInfo`, the remote arm's three
traps, the corrected §2.5 no-cookie mechanism, the absolute overlay).

What round 3 caught is **fix-landing and the revision's own new text**, which
is the expected residue this late:

- **A real logic bug in the round-2 `shadows` rule.** `take (length pat - 1) pat
  \`isPrefixOf\` cand` compares `RouteSeg` with its derived `Eq`, so `Cap` and
  `Lit "x"` are *structurally* unequal — the rule reported "not shadowed" for
  exactly the case it was written to catch. Three reviewers found it
  independently; the fix is pointwise `accepts`, as the length-exact case
  already used.
- **A fix that landed as selectors with no element to match.**
  `.site-preview-head` was added to the CSS but §3.2 never assigned the class
  to the header div, so the Back button stayed fully lit — the round-2 defect
  re-emerging one layer down.
- **A round-2 fix that landed in one of its two stated places.** §5.2 still
  said "The local arm is atomic" after §2.4 had been rewritten to say it is
  not.
- **A backwards rewording.** "`loaded` is also cleared by the iframe's own
  `onLoad`" reads as `loaded = false` ⇒ spinner for ever — the opposite of the
  fix. One word.

## Triage

| # | Finding (merged) | Reviewers | Bucket | Where fixed |
|---|---|---|---|---|
| 1 | `shadows` used Eq-based `isPrefixOf` where the semantics is `accepts` → the claimed caught case is not caught | Architect, Security, CTO | IN SCOPE | §2.3 pointwise `accepts`; the `(_, Just Rest)` arm too |
| 2 | `.site-preview-head` had no producing element | Architect, Security, Designer | IN SCOPE | §3.2 Header: `<div class="page-head site-preview-head">` |
| 3 | §5.2 still said the local arm is atomic | Architect, Security | IN SCOPE | §5.2 rewritten for both arms |
| 4 | `loaded` polarity backwards | Architect, Security, Designer | IN SCOPE | §3.2 `onLoad` sets `loaded` true; §3.1 comment |
| 5 | §4's stale "no credentials sent from an opaque origin" | Security | IN SCOPE | scoped to CORS-mode requests |
| 6 | `site_no_index` needs `errJsonCode`; detection must be on the code, not the 404 status | Security | IN SCOPE | §2.1 + §3.1 detection rule |
| 7 | WU-2 never named the `DispatchRoutesSpec` shadowing case | CTO | IN SCOPE | WU-2, both directions |
| 8 | WU-3's record-literal reason was false | CTO | IN SCOPE | WU-3: grep recorded as empty |
| 9 | Eight round-2 back-references pointed at the wrong rows | Security, CTO | IN SCOPE | corrected |
| 10 | `SiteDisabled` comment contradicted `noSitePreviewStore` | CTO | IN SCOPE | §2.1 comment |
| 11 | Header presence not enumerated for `no-index` / `failed` | Designer | IN SCOPE | §3.2: "the same header" |
| 12 | WU-4 omitted minting's Cancel, the no-index panel, the failed branches | Designer | IN SCOPE | WU-4: added |
| 13 | The two CSS rules gated differently; three `.site-preview` selectors matched nothing | Designer | IN SCOPE | §3.2: one gate, dead selectors dropped |

## Gate status

| Requirement | State |
|---|---|
| Five independent reviewers | ⚠️ four returned; **Product timed out** |
| Baseline / operator directions not reopened | ✅ |
| No scope added | ✅ (0 NEW REQUIREMENT) |
| Every IN SCOPE finding fixed in the design | ✅ |
| All five APPROVED | ❌ — round 4 required (Product must be re-run) |

**Next step:** round 4. The residue is now small (13 findings, mostly
fix-landing), so round 4 should re-run the Product Manager and ask the other
four to check only the round-3 fixes.
