# Revision history for seal-harness

## 0.1.0.0 — unreleased

* **A secret the agent handles no longer reaches a transcript.** A vault value
  used to be written to disk in cleartext: a `SECRET_MANAGE put` stored the
  secret as the tool call's *argument*, and a `get` wrote the value back as its
  *result* — and in a sub-agent's session **neither** was redacted at all, so
  every delegated session that touched the vault left the plaintext on disk.
  Both are now redacted wherever a tool call outlives its turn:
  `conversation.jsonl` (what the web view, `SESSION_MANAGE get` and a resumed
  session read), `entries.jsonl`, the debug `requests.jsonl` and
  `responses.jsonl`, and the confirmation prompt text.

  A transcript now shows `{"action":"put","name":"GH_TOKEN","value":"<redacted:secret>"}`
  — what was done and to which key, with the value gone. A `get` shows
  `{"action":"get","name":"GH_TOKEN"}` with `<redacted:secret>` for the result.
  The `value` key appears only when one was supplied, so `delete` and `list`
  read exactly as before.

  Two consequences to know about:
  - **Rotate any secret that was stored through an agent before this release.**
    This stops new writes; it cannot unwrite old ones.
  - A sub-agent that reads a secret no longer sees it on later turns: the
    loop rebuilds context from the redacted transcript, so the value is gone
    from the child's own history too.

  The web transcript view now shows the `SECRET_MANAGE` row (it was filtered
  out entirely), which is safe because the value is redacted before the row is
  ever written.

  **The reply the model sends is scrubbed too, not just the file.** The agent
  loop delivers its final answer to the human on a second route — the
  `aeOnStop`/`ccSend` hooks — which no redaction touched. A sub-agent's worker
  captures that copy as the summary it reports to its parent, so a value the
  model read and then echoed into its own reply landed in the *parent's*
  `agent-completions.jsonl` and then in the parent's `conversation.jsonl`,
  after the child's own transcript had already been cleaned. The copy that
  leaves the loop is now scrubbed with the same values, so what the parent is
  told is clean as well. (A value the model echoes into its own prose is still
  only scrubbed where it is *delivered or written* — issue #127 tracks the
  general case.)

* **Delegated sessions now honour `config.toml`.** An agent session you hand
  off (or one an agent spawns) used to run on baked-in loop limits — 90 turns,
  3 model retries, a 1-second first retry — no matter what the file said, so a
  handoff given a long job died at 90 turns while the session that spawned it
  kept going to `max_turns`. Children and handoffs now resolve `max_turns`,
  `max_model_retries` and `model_retry_base_delay_ms` from the same config the
  top-level turn uses.

  **A handoff session can now be named when you start it.** `AGENT_MANAGE`
  `action=handoff` takes an optional `description` — what the session is
  working on, in 3–5 words — which becomes the new session's title in the
  sidebar, the chat header and `/tab list`. Without it the session keeps its
  previous name (its agent's), so nothing changes for callers that do not pass
  one.

  Why a per-call name instead of a config default: the caller is the only party
  that knows what the session is *for*. A single global default would title
  every handoff the same thing, which reads worse than the agent's name as soon
  as there are three.

  ```
  AGENT_MANAGE action=handoff id=coder goal="..." description="Setup repo step"
  ```

  Delegated sessions still do not write a `seal.log` of their own (`aeLogPath`
  is `Nothing` in the worker), so their per-turn diagnostics remain invisible;
  that is unchanged here and is follow-up work, not a regression.

* **Restarting `seal serve` no longer loses the enrollment code.** With no
  passkey registered, every start now mints and prints a fresh code, so the
  code is on the console at each startup instead of only on the first one.

  Before, a restart kept the grant the previous start had minted (10-minute
  lifetime) and printed only "an enrollment grant … is still valid for 42s". The
  plaintext code is never stored — only its digest — so a code that had scrolled
  past was unrecoverable, and with nothing enrolled there was no passkey whose
  assertion could authorize a new one. Changing the bind host or origin and
  restarting, the case in issue #417, left the gateway with no way in. The old
  grant is now replaced: the code you were holding stops working when you
  restart.

  Once any passkey is registered the old behaviour stands — a live grant is
  preserved, because there a restart must not invalidate a token you minted.

* **Untrusted tool calls can now run on several named machines.** A new
  `~/.seal/machines.toml` declares execution machines by name, and a session
  picks one. Every untrusted opcode (`SHELL_EXEC`, `BIN_EXEC`, `FILE_READ`,
  `FILE_WRITE`, `FILE_PATCH`, `SEARCH_FILES`, `PROCESS_MANAGE`, `SETUP_REPO`)
  accepts an optional `machine` argument, so one session can act on more than
  one operating system.

  The machine is chosen per call and is **not sticky**: a call that omits
  `machine` uses the session's machine every time, never the last one named. An
  unknown or unusable name is a tool error listing the valid choices, and it runs
  nothing anywhere — there is no fallback to another machine, and none to
  `local`.

  `local` is implicit (never declared in the file) and selectable only when
  `security.toml` sets `allow_localhost = true`, which is the default. A "remote"
  machine may not be this machine: a loopback host is rejected at config load,
  and a machine presenting the harness's own SSH host key is refused at connect.

  Host keys are pinned in one harness-owned file, `~/.seal/exec-known-hosts`,
  which Seal populates itself. The first connection to a machine shows its
  fingerprint and asks you to confirm; a **changed** key is refused outright and
  is never offered for re-adoption. Where no human is present (chat channels,
  unattended runs) an unknown key is refused rather than adopted.

  `seal` now has `/machine list`, showing the selectable machines, the default,
  and any configured-but-unusable machine with the reason. The machine also
  appears on the TUI tab line, the TUI session list, the startup banner, and the
  web sidebar.

  **Configuration schema change — `mode` is gone.** `~/.seal/security.toml`
  loses `[untrusted_execution] mode` and gains `allow_localhost` (default
  `true`). `mode = "remote"` becomes `allow_localhost = false`; an absent or
  `mode = "local"` section becomes `allow_localhost = true`. The existing
  `[untrusted_execution.remote]` table is migrated into `machines.toml` as a
  machine named `default`, its `known_hosts` value is dropped, and the old block
  is removed from `security.toml` once the new copy is written. An install with
  none of these files keeps working exactly as it does today.

  > **Downgrade warning.** The migration REMOVES `[untrusted_execution] mode`
  > from `security.toml`. Rolling the binary back afterwards leaves no such
  > section, and the older codec's default is `mode = "local"` — so a downgraded
  > install silently reverts to running untrusted code on the harness machine
  > even if you had configured a remote one. **Before downgrading, re-add the
  > section by hand:**
  >
  > ```toml
  > [untrusted_execution]
  > mode = "remote"
  > ```
  >
  > …with your remote coordinates back under `[untrusted_execution.remote]`.
  > This is not mitigated in code: retaining `mode` alongside `allow_localhost`
  > would mean two sources of truth for one security decision, which is the
  > failure this change exists to remove.

  The `-f remote-only-untrusted` build (no local executor in the artifact) now
  requires `allow_localhost = false` and **refuses to start otherwise**, in both
  boot paths. That refusal previously had no call site at all.

* **"Branch session from here" now inherits history.** The button opened the
  new-tab composer with a branch field filled in, then produced a session with
  none of the parent's transcript. Two independent faults: the gateway had no
  branch handling at all — `POST /api/tabs/new` silently discarded the
  `branch_from` field — and the value it sent was a frontend **render index**,
  not a session id, so even a correct gateway could not have resolved it.

  A branch now carries the transcript up to the row you pick. The composer
  sends the parent session id plus an explicit **conversation length**, and the
  gateway copies that many `conversation.jsonl` lines (byte-exactly) along with
  the matching `entries.jsonl` prefix, so inherited rows keep their tool-call
  boxes, thinking blocks, and per-message model labels.

  **The new session's workdir starts empty, and no repo is inherited.** Neither
  is an omission: the transcript records tool inputs and outputs, never
  filesystem snapshots, so a past workdir state cannot be reconstructed, and
  copying the present one would misrepresent every branch taken from an earlier
  row. Repo metadata is not carried either — `repo_url` promises "the repo
  cloned into this workdir", which would be untrue of an empty one. The
  composer's repo box is cleared in branch mode so a clone is always explicit;
  paste a URL there to clone before the first turn.

  A `branch_from` without a conversation length is now a **400**, not a silent
  empty session: a client that sends the former is by definition branching, and
  quietly returning an empty session is the exact failure this fixes. Session
  ids are minted from the clock at millisecond resolution, so branching now
  refuses to write into an id that already names a session rather than risk
  clobbering it.

  Also fixes a latent transcript-reconstruction bug found while threading the
  anchor: the writer records `erConvLen` as a **delta** for harness entries
  (a skill load or `SETUP_REPO` result contributes one line), but all three
  reconstruction paths treated it as an absolute position. Those entries lost
  their conversation line whenever reconstruction started mid-transcript, which
  full reads (always starting at 0) never exposed.

* **Linux x86_64 release binaries are fully static.** The `x86_64-linux`
  artifact is now a static musl ELF with no dynamic loader and no embedded
  `/nix/store` paths, so it runs on a machine without Nix. The portability check
  now fails on a dynamically linked Linux artifact instead of warning, and
  `make static` builds and verifies it directly. macOS continues to ship the
  bundled-dylib tree.

* **The enrollment link now works, and `enroll` prints it.** Two changes to the
  first-run enrollment journey, both reported from real use.

  Following the `…/#enroll=<token>` link that `seal serve` prints used to land
  on a setup screen with an **empty** "Enrollment token" field and the hint
  "Paste the token printed in the terminal". The token had in fact been captured
  and every request was carrying it — but the page asked for manual work that
  was already done, which reads as "the link did nothing". A captured token now
  renders a one-line confirmation instead of the field, with a "Use a different
  token" reveal for the case where the link's token has expired and the operator
  holds a fresh one. With no token in the URL, the screen is unchanged.

  `seal access-control enroll` writes a strict two-line contract to stdout:
  **line 1 is the token and nothing else**, **line 2 is the ready-made enroll
  link**. An automated system helping with enrollment can therefore show the
  operator a link, or take line 1 as the secret, without reimplementing the
  composition. The token stays on line 1 even when no origin resolved (line 2 is
  then omitted); a `--no-token` window grant prints one explanatory line, since
  it carries no secret to put in a link. Hints remain on stderr.

* **Configure the gateway coordinates before the first passkey.** New
  `seal access-control configure [--host HOST] [--port PORT] [--tls|--no-tls]
  [--tls-cert PATH --tls-key PATH] [--tls-host NAME]... [--origin URL]
  [--rp-id DOMAIN]` persists the final bind host/port, TLS settings and the
  external origin/`rp_id` in `~/.seal/security.toml`. A passkey is bound to the
  `rp_id` it was created for, so this must run before the first enrollment if
  clients will use a name other than `localhost`. It refuses to write a config
  that would orphan an enrolled credential or fail to boot, and it preserves
  `[access_control] mode` (the web setup wizard still runs). `--origin` also
  replaces the previous managed origin in the WebSocket allowlist.
  `seal access-control reset --yes` deletes all enrolled passkeys; the recovery
  order is reset -> configure -> serve -> enroll.

* **The dead `--server-host` / `--server-port` surface is gone.** They were
  parsed into a `[server]` config object that no code read; the listener has
  always come from `~/.seal/security.toml`. `--print-config` no longer emits a
  `server` object, a `[server]` table in `config.toml` is ignored, and the flags
  are rejected in either position. Use `seal access-control configure` instead.

* **`[gateway] ws_port` is gone, and `max_turns` now defaults to 200.** The
  WebSocket stream has shared the gateway's HTTP port since the single-port
  change, so `ws_port` was a knob whose only effect was to be ignored; it is no
  longer decoded (a file that still sets it parses, the key is dropped on the
  next rewrite). `max_turns` — the tool-use iterations allowed in one turn
  before the loop stops — was 90 and is now 200; long tool-driven tasks
  routinely hit the old ceiling. A config file that sets `max_turns`
  explicitly is unaffected.

* **The web gateway's settings moved to `security.toml`.** `[gateway]` — the
  bind host and port, the WebSocket Origin allowlist, `static_dir`, and the TLS
  pair — now lives in `~/.seal/security.toml` beside the vault and
  `untrusted_execution`, because a bind address is not a setting an agent
  should be able to change. It is no longer in `config.toml`, so a future
  `CONFIG_UPDATE` opcode typed on the runtime config, and the gateway's own
  `updateRuntimeConfig` writer, cannot express a change to it.

  `seal serve` or `seal tui` migrates an existing `config.toml` on the next
  boot: the table is moved into `security.toml` when that file has none of its
  own (the usual upgrade case — `security.toml` exists but has never held a
  gateway table), and `security.toml` wins if both carry one. Until that boot,
  `seal provider`/`seal model`/`seal agent`/`seal channel` refuse to write
  `config.toml` rather than silently drop the table, and `seal access-control`
  keeps reading it read-only so its origin checks stay correct. Rolling the
  build back does not move the table back: copy `[gateway]` from
  `security.toml` into `config.toml` by hand.

* **A fourth provider: any OpenAI-compatible endpoint.** `openai-compatible`
  (label "OpenAI-compatible", shown as "OpenAI-compatible (custom /
  self-hosted)" in dropdowns) reuses the OpenRouter client — both speak
  `/v1/chat/completions` — and differs in exactly one way: it has **no**
  built-in base URL. The endpoint is required input
  (`[providers.openai-compatible] base_url`, or the setup wizard's "API
  endpoint" field), and resolution fails with an actionable message rather
  than defaulting to `api.openai.com`, so a key meant for a self-hosted server
  is never sent to a third party. Its vault credential is
  `OPENAI_COMPATIBLE_API_KEY`.

  **Renamed in this release.** This type used to be `openai` with vault key
  `OPENAI_API_KEY`. Those now belong to **real OpenAI** (see below); the
  generic type is `openai-compatible` with `OPENAI_COMPATIBLE_API_KEY`. There
  are no users of the old ids, so there is no migration — but a config written
  before this change has to be re-keyed by hand.

* **Two built-in providers: OpenAI and Ollama Cloud.** `openai`
  (`https://api.openai.com/v1`, vault key `OPENAI_API_KEY`) and
  `ollama-cloud` (`https://ollama.com/v1`, vault key
  `OLLAMA_CLOUD_API_KEY`) both reuse the OpenAI-compatible client and carry
  their endpoint, so the setup wizard and the Providers page neither ask for a
  Base URL nor for a unique name — one paste of an API key is the whole
  configuration. Both still honour an explicit
  `[providers.<id>] base_url` for a corporate proxy or local mirror. `/api/providers`
  now lists six providers.

  Vault keys are injective per type: deleting one provider never deprovisions
  a sibling. `ollama-cloud` deliberately has its own key rather than sharing
  `OLLAMA_API_KEY` with local Ollama, so removing one cannot remove the other.

  Because "Test connection" is only useful if it actually reaches the endpoint,
  the OpenAI-compatible client's `listModels` now asks the endpoint's
  `/models` (it used to answer with one static id). That call backs the
  wizard's Test button and `/model list`, so a wrong URL or a rejected key
  surfaces as a real error instead of a cheerful "ok". With no credential the
  call is skipped and the configured default is returned, as before.

* **OpenAI-compatible providers can be named.** Creating one from the
  Providers view or the setup wizard now requires a unique id (1-32 characters
  of `a-z`, `0-9` and `-`). The id becomes the `[providers.<name>]` config key,
  the value sessions and agent defs store, and the stem of a per-instance vault
  key (`PROVIDER_APIKEY_<NAME>`), so several endpoints can coexist instead of
  sharing one `openai` slot. The chosen name is what the Providers list shows.
  The built-in `openai` instance keeps its legacy `OPENAI_API_KEY` name.

* **A first run can now be completed in the browser.** `seal serve` serves a
  guided wizard before the app: create the vault (local `age-keygen` key,
  YubiKey, or your own age identity), then add an LLM provider. It reaches
  parity with the CLI's `/vault setup` for the three backends, writes only the
  three vault-key fields, and never returns key material to the browser. The
  gate is blocking — there is no skip — and the two routes it uses
  (`GET /api/setup`, `POST /api/setup/vault`, plus `POST /api/setup/vault/reopen`
  and `POST /api/providers/:name/test`) sit behind the passkey middleware and
  the mutation origin guard. The CLI remains the way to rotate a key.

* **A `startup`-mode vault needs one `reopen` after a first-run setup.** A
  vault created from the wizard is opened in `on_demand` mode for the rest of
  the process. If `security.toml` asks for `startup`, the wizard's vault step
  reports "locked" with a Reopen action (which unlocks it) until that is done —
  `seal serve` does not unlock at boot. Nothing is lost: the vault is on disk
  and `seal tui`'s `/vault unlock` does the same thing.

* **`age` is now invoked with single-token option forms.** The vault encryptor
  passes `--decrypt --identity=<path>` and `--encrypt --recipient=<value>`
  rather than separating the value, so a stored value that begins with `-` can
  never be read as a flag (AGENTS.md invariant 2).

* **`mkAgeEncryptor` rejects a malformed recipient or identity path.** Both
  credentials are validated at the single choke point every caller goes
  through (CLI, gateway, a hand-edited `security.toml`), so a vault configured
  with a broken value now fails loudly at open time with "invalid recipient" /
  "invalid identity path" instead of failing later inside `age`. This is a
  behaviour change for the CLI: a config that used to limp along now refuses to
  open the vault.


* **Mutating API requests must come from the gateway's own origin.** The REST
  API was reachable from any page in the operator's browser: the router
  answered `OPTIONS` for every path with `Access-Control-Allow-Origin: *`, so a
  cross-origin JSON POST landed, and any cross-origin page could *read*
  `GET /api/sessions` and every transcript. A passkey session does not fix this
  on its own — the cookie travels on cross-origin requests, so a hostile page
  can drive cookie-authenticated mutations (CSRF).

  Every `POST`/`PUT`/`DELETE` (and `GET /api/setup`) now requires `Origin` to
  match the origin the boot plan resolved for the gateway — the same value
  WebAuthn verifies `clientDataJSON.origin` against. When that origin is
  loopback, any loopback alias is accepted, on any port: the SPA is reached at
  `http://127.0.0.1:<port>` in the e2e harness and `http://localhost:5173`
  behind the vite dev proxy, while the boot plan canonicalises a loopback bind
  to `http://localhost:<port>`. Clients that send no `Origin` at all (curl, the
  chat channels, the test suite) are unaffected unless they also declare
  `Sec-Fetch-Site: cross-site`.

  With `access_control.mode = "none"` on a wildcard bind there is no resolvable
  origin and no gate: mutating requests are allowed from anywhere, as before.

* **The API no longer sends permissive CORS headers.** `Access-Control-Allow-Origin: *`
  is gone from every response, and `OPTIONS` answers `204` with no grant (the
  passkey endpoints already sent none). Nothing in the repository depended on
  it — the SPA and the Swagger page are same-origin and the chat channels are
  HTTP clients — but any out-of-tree browser client that relied on reading the
  API cross-origin will stop working. Note that the WebSocket allowlist is
  still exact (`http://localhost:<port>`), so a browser opened at
  `http://127.0.0.1:<port>` can use the REST API but not the live stream; open
  the gateway at the URL its banner prints.

* **`[gateway] host` now actually binds, and defaults to `localhost`.**
  The `host` value never reached the listener: `runGateway` set only the port
  on Warp's `Settings`, and Warp's default host preference is the IPv4
  wildcard, so the gateway bound every interface while the banner, the derived
  WebSocket/WebAuthn origins and the "reachable from another machine" warning
  all described a loopback listener. `warpSettingsFor` passes the host through,
  so the warning now corresponds to reality. The default changes from
  `127.0.0.1` to `localhost` because that is the origin a passkey ceremony is
  verified against (and the one name browsers treat as a secure context) — with
  the literal address the printed boot URL named an origin a browser would never
  send (`canonicalOriginFor` canonicalises loopback to `localhost`), so the
  address the operator was told to open was not the origin being verified, and
  neither matched the interface set actually bound. A `[gateway] host` that cannot bind (blank,
  whitespace, a URL or path, a bracketed IPv6 literal) or does not resolve is
  now refused at boot, with a message naming the key, instead of failing inside
  Warp after the banner.

  **Upgrading:**
  - A gateway that was reachable from another machine only because of the
    implicit wildcard bind is now loopback-only. Set `host = "0.0.0.0"` (or a
    specific address) to expose it again.
  - `host = "*"` — a spelling the old code accepted because `host` was cosmetic
    — is refused as unresolvable. Use `"0.0.0.0"` or `"::"`.
  - `http://127.0.0.1:<port>` no longer matches the WebSocket Origin allowlist
    (only `http://localhost:<port>` does). In passkey mode it would not have
    authenticated anyway: the session cookie is host-scoped. `localhost` may
    resolve to `::1` first, so a client hardcoded to `127.0.0.1` may need the
    name.

* **The first run writes documented `config.toml` and `security.toml`
  templates.** A fresh install had neither file, and both loaders treat "absent"
  as "use the built-in defaults" — Seal worked, but every option was invisible
  until someone read the source. Both files now spell out the default for every
  option, written out where that resolves identically to leaving the key out and
  commented out otherwise (an unset value, a name only the operator knows, a
  machine-absolute path, or a value derived from another key). `security.toml`
  stays almost entirely comments on purpose: absence of `[access_control]` is
  what keeps the gateway fail-closed, and `[untrusted_execution]` does not mean
  the same thing in a `-f remote-only-untrusted` build. The templates are
  embedded in the binary, so they are always the version it shipped with.

  **Upgrading:**
  - An existing `config.toml` or `security.toml` is never overwritten, so an
    install that already has one gets no template. To see it anyway, copy the
    templates out of the repository (`config/templates/`) rather than deleting
    your file: `security.toml` holds your vault and untrusted-execution
    settings, and no template can restore those for you.
  - The scaffolder defers `security.toml` while `config.toml` still holds
    pre-split vault fields, so the one-time migration still moves them.
  - A re-encode (any `seal access-control …` write, `/vault setup`, a `/provider`
    change) does not preserve comments, then or now.

* **Web access control (passkeys).** `seal serve` gates its HTTP API and
  WebSocket stream behind WebAuthn passkeys, configured in
  `~/.seal/security.toml` under `[access_control]`. Three states: absent →
  *unconfigured* (only the setup screen is served), `mode = "none"` → *open*
  (an explicit waiver), `mode = "passkey"` → every request needs a
  passkey-backed session. Credentials moved out of `security.toml` into a
  gateway-owned `~/.seal/credentials.toml` (0600), so a login no longer rewrites
  the boot-critical document. Enrollment is authorised by a short-lived,
  one-shot **grant** — a token from `seal access-control enroll`, a
  loopback-confined window during bootstrap, or a 120 s assertion from an
  already-enrolled passkey — never by a session cookie. `rp_mismatch` (every
  credential registered for another address) is derived from the store instead
  of stored, so it clears. An audit trail lands in
  `~/.seal/state/access-control.log`.

  New commands: `seal access-control status`, `enroll [--ttl N[s|m|h]]
  [--no-token] [--force] [--cancel]`, `disable --yes`, `reset --yes`,
  `migrate-credentials`.

  **Adding a passkey on another device.** `/access` → "Add a passkey" now
  mints a **link** (a file-backed `ui_token` grant, five minutes, single use)
  instead of running the ceremony in the browser that clicked it, because the
  passkey an operator adds is usually for a different device. Open the link
  there; "Add the passkey on this computer" performs the same enrollment
  locally. A captured `#enroll=` token is no longer discarded when the gateway
  reports a usable credential — that count is gateway-side, so a phone holding
  a valid link was losing it on arrival.

  **Upgrading:**
  - A pre-split install that kept credentials in
    `[access_control.credentials.*]` makes `seal serve` refuse to start and
    names `seal access-control migrate-credentials`. Nothing is migrated
    silently.
  - `POST /api/auth/waive` is **removed**. Disabling access control is
    terminal-only: `seal access-control disable --yes` (stop `seal serve`
    first). The setup screen now prints the instruction instead of offering a
    button.
  - Enrollment uses `X-Seal-Enroll-Token`; `X-Seal-Setup-Token` is retired.
    Tokens expire — ten minutes for a CLI token, five for a window, 120 s for an
    assertion — and a successful enrollment consumes them. A restart no longer
    mints a new token while one is still valid; use `enroll --force` to replace
    it.
  - `seal access-control reset --yes` now also deletes `credentials.toml` and
    the grant artefacts, and refuses while `seal serve` is running.
  - `[access_control]` with no `mode` line no longer means "open": absence
    means passkey when credentials exist, and *unconfigured* otherwise. Only a
    written `mode = "none"` turns access control off.
  - Enrolling works in `mode = "none"`, so an open gateway can be locked down
    from the web UI; it can never be turned back off from there.

* **The gateway can serve HTTPS itself.** `[gateway] tls_cert` and `tls_key`
  (PEM paths) switch the listener from plain HTTP to TLS, so a passkey ceremony
  no longer needs a reverse proxy in front. `[gateway] tls = true` alone is the
  whole configuration: the paths default to `keys/tls/cert.pem` and
  `keys/tls/key.pem`, and a missing pair is generated with `openssl` on the next
  start. The startup banner reports
  `https://` / `wss://`, and the WebSocket `Origin` allowlist derives its scheme
  from the listener rather than assuming `http://`. Turning TLS on also makes
  `[access_control] origin` mandatory and `https://` — the derived loopback
  origin would otherwise never match — and a half-configured certificate/key
  pair is refused at boot instead of failing inside the handshake.

  A generated certificate is valid for **397 days** — Chromium and WebKit reject
  anything longer with `ERR_CERT_VALIDITY_TOO_LONG` — and its subject
  alternative name covers `localhost`, `127.0.0.1`, `::1`, the machine hostname,
  the `[access_control] origin` host, every local interface address (LAN, VPN and
  overlay) and every entry in `tls_hosts`, which is listed first and becomes the
  CN. **Upgrade note:** a 10-year certificate generated by an earlier build is
  replaced the first time this version starts, because no browser will accept
  it; the previous pair is kept next to it as `*.bak`, and the new certificate
  must be trusted again on every device. A pair named by `tls_cert`/`tls_key` is
  never validated or replaced — only pairs Seal generated at the default paths
  are maintained. A warning is logged when a generated pair comes within 30 days
  of expiry.

  A generated certificate is self-signed, and that is not enough for passkeys:
  since Chrome 110 a browser disables WebAuthn on any certificate it does not
  trust, so the file has to be installed on the client device and marked
  trusted. TLS also does not make a bare IP usable — a WebAuthn RP ID must be a
  domain string — so `tls_hosts` has to name a hostname the device will use.
  `tailscale cert` remains the frictionless option when a tailnet is available.

* **The gateway no longer refuses a non-loopback bind in remote mode.**
  `untrusted_execution.mode = "remote"` used to make `seal serve` exit rather
  than bind anything but loopback. That was a compensating control for an
  unauthenticated config write that could flip `remote` to `local`
  (design 2026-07-22, V6); the write path's type is now `RuntimeConfig`, which
  cannot name `[untrusted_execution]` at all, so the attack is unrepresentable
  rather than merely blocked. The refusal had also become counter-productive:
  remote mode is the configuration where the agent cannot reach the harness
  binary or its environment, so refusing to bind it on a network address
  pushed operators toward `mode = "local"`, which is strictly weaker. A
  non-loopback bind now logs a warning and serves, in every configuration.

* Project scaffolding. Subcommand CLI built on `configuration-tools`, a
  `ReaderT Env (KatipContextT IO)` application monad, IORef-based mutable
  state, and katip structured logging. The `greet` / `tick` commands are
  placeholder scaffolding demonstrating the patterns; they will be replaced
  by the SealOp ISA implementation (see the implementation plan in
  `docs/`).
