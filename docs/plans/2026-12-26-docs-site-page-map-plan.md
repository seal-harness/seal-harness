# Documentation site — the page map

<!-- branch: docs/landing-and-docs-site -->
<!-- base: main -->
<!-- status: draft — page map for review; the introduction page is built. -->

## Goal

A **complete** public documentation site for Seal Harness: one page per part of
the product, in the operator's vocabulary, each verified against the code.

The site machinery already exists (`site/` — Markdown + a hand-rolled Node
builder, 57 tests). This plan is the *content* map: which pages exist, what each
one must say, and in what order they ship.

## Where the site stands today

| Page | Status |
|---|---|
| `index.md` — landing | shipped |
| `docs/index.md` — docs home | shipped |
| `docs/introduction.md` — **the seven data structures** | **shipped (this branch)** |
| `docs/getting-started.md` | shipped — **needs a refresh** (see below) |
| `docs/sessions-and-workdirs.md` | shipped |

### The refresh `getting-started.md` needs

That page was written 2026-11-21 and pins facts that have since changed on
`main`. It is now wrong in four places:

| It says | `main` today |
|---|---|
| "the first-run setup wizard has **exactly two steps**" | five steps: passkey, vault, provider, machines, repository (the last two optional, so only vault + provider gate completion) |
| "**Allow from** — Leave blank to allow all" | a `Who may write` radio: **Only these people** / **Anyone**, labelled "Not protected" when anyone |
| "Open **Secrets** in the sidebar" | **Settings → Secrets** (`/settings/secrets`) |
| "Open **Repos**" | **Settings → Repositories** |

Its `content.test.mjs` assertions pin three of those wrong facts, so the tests
must change with the page. **This is the first work unit** — a getting-started
guide that describes a UI that does not exist is worse than no guide.

## The page map

Grouped the way the sidebar groups them. `_nav.json` order is the sidebar order.

### Get started

| Page | What it must say |
|---|---|
| `docs/index.md` | docs home — one paragraph, then the link list (exists) |
| `docs/introduction.md` | the seven data structures; the API + web frontend (shipped) |
| `docs/getting-started.md` | install → gateway → the five setup steps → first session (exists; **refresh** WU-1) |
| `docs/sessions-and-workdirs.md` | the workdir model (exists) |

### Core concepts

| Page | What it must say |
|---|---|
| `docs/secrets-and-vault.md` | the age-encrypted vault; the three key types (local, YubiKey, your own age key); the three unlock modes; names-only listing and the write-only value; `[A-Za-z0-9_-]+` names; hardware-token support; rekey |
| `docs/providers.md` | the six provider types and how each is reached; the vault key name per provider; default provider and default model; custom OpenAI-compatible instances (name, base URL, own vault key); Ollama readiness; `/provider` vs the Providers page |
| `docs/channels.md` | Signal + Telegram only; per-channel fields; **who may write** as the access-control boundary; the token in the vault, never shown; chunk limits; the `/channel` wizard |
| `docs/machines.md` | what a machine is (SSH target for untrusted execution); `local` and `allow_localhost`; host/user/port/key/auth; the implicit local machine; unreachable/unusable machines and why; host-key pinning; `~/.seal/machines.toml` |
| `docs/repositories.md` | registering vs cloning; the three credential kinds (PAT, deploy key, bot account); the derived vault key `seal-<kind>-<id>` and the reuse-existing-secret path; `GH_TOKEN` injection; why `gh auth login` is refused; deploy-key rotation; the repo check |
| `docs/sessions.md` | the session as the unit; the transcript as source of truth; **marks** (Active / On hold / Done / Abandoned); archive; branching (transcript yes, workdir no); sub-agents and their transcripts; session search; the context window and compaction |
| `docs/active-tabs.md` | what a tab is (a persistent reference to a session or a harness, not a terminal pane); the four rail groups and their order; tab kinds; why several channels can point at one session |

### Using Seal

| Page | What it must say |
|---|---|
| `docs/web-ui.md` | the app's shape — the session rail, the session page, the composer, files, settings, automation, health, machines; what each page is for |
| `docs/transcript.md` | reading the transcript: rows, tool calls, the level-of-detail control, raw JSON, attribution (which channel, which machine) |
| `docs/files.md` | the file explorer: browsing, previews, downloads (chunked), where a session's workdir is, the machine it lives on |
| `docs/automation.md` | **Schedules** (cron) and **Channels** under the Automation section; what a schedule is, its state, the provider/model choice |
| `docs/agents-and-skills.md` | agent definitions, skills, memory — the Audited stores; how a session binds an agent; the auto-loaded skills |
| `docs/asking-a-human.md` | `ASK_HUMAN` / `SHOW_HUMAN`: how a question reaches you, on which surfaces, and how you answer it |
| `docs/chat-channels-usage.md` | driving Seal from Signal/Telegram: slash commands, watch mode, notification policy, attachments in and out |

### Reference

| Page | What it must say |
|---|---|
| `docs/api.md` | the REST surface: the route families (`sessions`, `tabs`, `lists`, `secrets`, `providers`, `channels`, `machines`, `repos`, `skills`, `agents`, `cron`, `memory`, `files`), the WebSocket and its frames, auth (passkey cookies), the OpenAPI document; link to the published Swagger UI |
| `docs/opcodes.md` | the SealOp ISA: the trust levels, the wired catalog, the JSON in/out schema contract, ACK-before-execute, `/call OPNAME` |
| `docs/security-model.md` | the trust boundary: two-plane split, what an agent can and cannot touch, what is agent-immutable under `~/.seal/`, the audit log, `-f remote-only-untrusted` |
| `docs/config.md` | `~/.seal/config/config.toml` and `~/.seal/security.toml` and `machines.toml` and `repos.toml`; which values are secret and where the secret really lives; the git-versioned config tree |
| `docs/cli.md` | `seal` subcommands: `serve`, `tui`, `analyze`, `access-control`, `machine`, `repo`, `gen-openapi` |
| `docs/web-access-control.md` | passkeys, enrollment, TLS, reaching the gateway from another machine (today a link to `docs/` in the repo — should become a site page) |

## Work units

Each WU is one page (or one page plus its test file) so each is independently
reviewable and the strict link checker never deadlocks: a page may only link to
a page that already exists.

| WU | Scope |
|---|---|
| **WU-1** | **Refresh `getting-started.md`** for current `main` (five setup steps, `Who may write`, settings paths) and update its `content.test.mjs` assertions. Nothing else changes. |
| **WU-2** | `secrets-and-vault.md` + `providers.md` — the vault is the first thing a new user meets, and providers write into it. |
| **WU-3** | `channels.md` + `machines.md` — the two ways Seal reaches outward. |
| **WU-4** | `repositories.md` + `sessions.md` — the two structures the daily work happens on. |
| **WU-5** | `active-tabs.md` + `web-ui.md` — the interface that shows the above. |
| **WU-6** | `transcript.md` + `files.md` + `automation.md`. |
| **WU-7** | `agents-and-skills.md` + `asking-a-human.md` + `chat-channels-usage.md`. |
| **WU-8** | Reference: `api.md`, `opcodes.md`, `security-model.md`, `config.md`, `cli.md`. |
| **WU-9** | Move `docs/web-access-control.md` onto the site; add the sidebar sections and reorder `_nav.json` into the final shape. |

Update `_nav.json` in the same commit that adds a page (the builder fails on a
nav entry with no file, and an unnavigated page only warns).

## The rule every page follows

The docs-site learnings (`docs/learnings/2026-11-21-docs-site-learnings.md`) are
the standing rules, and WU-1 exists because one of them was not followed:

1. **Read the view, not the data model.** A guide written from the API tells
   users to look for fields the UI does not have. Every UI label in prose must
   appear verbatim in the source file that renders it.
2. **Pin reader-facing facts with tests.** Each page gets a
   `<page>.test.mjs` beside it in `site/test/`, asserting the handful of claims
   a reader would act on. Presence assertions, not prose judgements.
3. **No anchors, no root-relative hrefs, no dead links** — enforced by the
   builder, so a page cannot ship a link to a page that does not exist yet.
4. **Verify against `main`, not against a branch.** The branch is 105 commits
   behind as of this plan; a fact that was true in November may be false now.

## File scope

**New**
- `site/content/docs/{secrets-and-vault,providers,channels,machines,repositories,sessions,active-tabs,web-ui,transcript,files,automation,agents-and-skills,asking-a-human,chat-channels-usage,api,opcodes,security-model,config,cli}.md`
- `site/test/*.test.mjs` — one per page group

**Modified**
- `site/content/_nav.json` — add each page in its section
- `site/content/docs/getting-started.md` — the WU-1 refresh
- `site/test/content.test.mjs` — the same refresh

**Explicitly untouched:** `src/`, `frontend/`, `seal-harness.cabal`,
`site/build.mjs`, `site/template.mjs` (the builder and shell are complete; this
plan is content).

## Open questions

1. **`docs/` in the repo vs the site.** `docs/web-access-control.md` and
   `docs/web-search.md` are public docs living in the repo. Does the site become
   their home, or stay a separate layer that links to them? (WU-9 assumes the
   former.)
2. **Reference pages vs the Swagger UI.** `api.md` could be a hand-written map
   of the route families that links to the published spec, or generated from
   `openapi.json`. The plan assumes hand-written, linking to the spec.
3. **Screenshots.** None today (the site ships no fabricated assets). Do real
   screenshots of the web UI belong on these pages?
4. **Page granularity.** This is 19 new pages. Could `sessions.md` and
   `active-tabs.md` merge, and `transcript.md` / `files.md` with them?
