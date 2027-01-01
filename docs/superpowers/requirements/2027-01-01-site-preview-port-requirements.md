# Static site preview port — Requirements

**Status**: approved (2027-01-01, operator; flagged defaults accepted, with
default #1 revised: unset → gateway port + 1, and an OS-chosen port when that
one is taken). **Amended 2027-01-01**: an unparsable `preview_port` is a boot
refusal (operator's choice, option (b) of the design gate round 3) — see the
Behaviour bullet and Done-when 9.
**Branch**: `feat/site-preview-port` (to create)
**Scope**: the preview origin's listener binds a predictable port — `preview_port`
when set, otherwise the gateway's port + 1, else an OS-chosen port — so a
gateway behind a firewall needs exactly one known port opened for
*Open in new tab*.

> **What this document is.** The operator's review surface: complete
> user-facing behaviour, nothing else. ~2 minutes to review.

## Behaviour

- **`[gateway] preview_port`** in `~/.seal/security.toml` (beside `port` and
  `host`) is an integer 1–65535. It is independent of the gateway's `port`.
- **When `preview_port` is unset**, the preview origin first tries **the
  gateway's port + 1** — 9090 → 9091, 8443 → 8444, the default 8080 → 8081.
  Changing the gateway's `port` moves the preview port with it.
- **If that port cannot be bound** (already in use, or there is no port + 1
  because the gateway is on 65535), the preview origin **falls back to an
  OS-chosen port** and keeps serving. The log says which port it bound and that
  `preview_port` pins it — so a person behind a firewall can see what to open.
- **When `preview_port` is set**, that port and no other is used. If it cannot
  be bound, Seal does **not** fall back: the preview origin does not start, a
  warning names the port and `preview_port`, and *Open in new tab* is absent
  while the in-pane preview keeps working.
- **The address the browser opens carries the port actually bound**: the URL on
  the *Open in new tab* link, the `url` that `POST /api/files/site-preview`
  answers, and `previewOrigin` in `/api/health` all name it. A fallback port
  therefore still works locally — it is only unreachable through a firewall.
- **The preview origin still serves only `/s/<token>/…`** — nothing else is
  reachable on the port, exactly as today.
- **The bind address is the gateway's `host`** (no separate preview host). A
  loopback `host` puts the preview on loopback; a LAN address puts it on that
  address.
- **`preview_port` equal to `port` is a boot refusal**: `seal serve` exits
  before binding anything, naming both keys and how to fix it.
- **Changing the gateway coordinates from the CLI keeps the setting**:
  `seal access-control configure --port …` neither drops `preview_port` nor
  fills it in — an unset one stays unset and keeps following port + 1, a set one
  stays as written.
- **A `preview_port` that is not an integer is a boot refusal**, not a silent
  fall back to the default: `preview_port = "8444"` (quoted) or
  `preview_port = 8444.5` stops `seal serve` before anything binds, naming
  the key and the bad value. A `[gateway]` table still in `config.toml`
  carrying such a value is **also** a boot refusal (operator's decision,
  design gate round 4): `seal serve` stops and says the bad value is in
  `config.toml`, rather than warning and carrying on.
- **The in-pane Preview site is unchanged** (it is served from the gateway's own
  origin and port).

## What the user sees

`~/.seal/security.toml`:

```toml
[gateway]
host = "palermo.lab.mb.lan"
port = 8443
tls = true
preview_port = 8444        # optional: defaults to port + 1
```

The new tab opens `https://palermo.lab.mb.lan:8444/s/<token>/B-scrub.html`.

Boot refusal when the two ports are equal:

```
[gateway] preview_port is the same as port (8443).
  Set preview_port to another port, or remove it to use port + 1 (8444).
```

Log when the default port is taken and the OS chose one instead:

```
site preview origin: port 8444 is already in use; listening on 51837
instead. Set [gateway] preview_port in ~/.seal/security.toml to pin it.
```

Log when a set `preview_port` is taken:

```
site preview origin did not start: port 8444 is already in use. Set
[gateway] preview_port in ~/.seal/security.toml to a free port.
```

## Constraints

- **The preview port is a listener's address, so it lives in
  `~/.seal/security.toml`** with the rest of `[gateway]` — never in
  `config.toml`, and no opcode or agent-driven path can read or write it.
- **An explicitly set port is never silently replaced by another.** Only the
  default (port + 1) falls back; a fallback is always logged.
- **The origin boundary is unchanged**: the preview listener is still a
  separate port from the gateway, still serves only `/s/<token>/…`, and the
  mutation guard still refuses the preview port's `Origin`.
- **No change to the TLS certificate**: the same pair covers the preview
  origin (ports are not in a certificate).

## Out of scope

- The OS firewall itself (the operator opens the port).
- A reachability probe or any message in the UI about a blocked port.
- A `--preview-port` flag on `seal access-control configure` — edit
  `security.toml` for now.
- A separate `preview_host`.
- Any change to the in-pane (gateway-origin) preview.

## Done when

1. With `preview_port` unset and `[gateway] port = 8443`, `seal serve` binds
   `host:8444` for the preview origin and `/api/health` reports
   `previewOrigin` on 8444.
2. With `preview_port` unset and 8444 already in use, the preview origin still
   starts on an OS-chosen port, the log says so, and the *Open in new tab* link
   names that port.
3. With `preview_port = 9444`, the preview origin binds 9444 and *Open in new
   tab* opens a URL on 9444.
4. With `preview_port = 9444` and 9444 already in use, the preview origin does
   not start, the warning names the port, and *Open in new tab* is absent while
   the in-pane preview still works.
5. `preview_port = port` refuses to start, naming both keys.
6. `seal access-control configure --port N` preserves `preview_port` as it was
   (set or unset).
7. `docs/web-access-control.md` tells the operator to open the preview port on
   the firewall and names `preview_port`.
8. `make check` is green, and a person has run it against a real gateway with a
   known `preview_port` and opened the tab.
9. `preview_port = "8444"` in `security.toml` refuses to start, naming
   `preview_port` and the offending value; the same for a legacy
   `config.toml` `[gateway]` table.

## Notes for the design phase

Not requirements — facts so they need not be rediscovered:

- `src/Seal/Gateway/SitePreviewOrigin.hs`: `bindPreviewSocket` asks for port
  `"0"`; `runPreviewOrigin` reads `gcHost cfg` and calls `setPreviewOriginBase`.
  Bind failure is caught in `src/Seal/Command/Serve.hs` around the `forkIO` and
  logged as "site preview origin did not start", leaving `previewOriginBaseUrl`
  as `Nothing` → `POST /api/files/site-preview` answers 503 → the control is
  absent (A6 §4). The default-port fallback lives inside `bindPreviewSocket` /
  `runPreviewOrigin`; the set-port failure keeps that existing path.
- `src/Seal/Gateway/Config.hs`: `GatewayConfig` / `PartialGatewayConfig` /
  `defaultGatewayConfig` / `gatewayConfigCodec` / `withGatewayDefaults` — add
  the field here, next to `gcPort`. `gcPreviewPort :: Maybe Int` (Nothing = the
  default: port + 1) keeps "unset" distinguishable from a set value inside the
  binder; alternatively resolve the default in `withGatewayDefaults`, but then
  the fallback rule is not "unset" any more. Prefer the `Maybe`.
- `src/Seal/Config/Migrate.hs` (`gatewayKeys`) lists the keys the gateway codec
  reads, so the legacy `config.toml` migration knows what it may drop.
- `src/Seal/Command/AccessControl.hs`: `emptyGateway`, `applyGatewayDeltas` —
  the record update must carry the new field so `configure` preserves it.
- Boot checks (tls/host) in `src/Seal/Command/Serve.hs` ~line 290–310 are the
  place for the equal-ports refusal and its shape (`ioError (userError …)`,
  logged as `gateway: …`).
- `previewOriginAt` builds the URL from the port actually bound, so no
  frontend change is expected.
