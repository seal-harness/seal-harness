/**
 * Singleton WebSocket client for the Seal live-stream endpoint.
 *
 * Rebuilt against Seal's gateway (Seal.Gateway.Stream + StreamBroker). The
 * structure mirrors the reference client: auto-reconnect with exponential
 * backoff (250 ms → 5 s, jittered) and NO fixed attempt cap, a status union
 * with subscriber notifications, `lastError` to distinguish hard errors from
 * clean closes, and a focus-state machine that re-sends the last focus op
 * with the most recent entry id as `since` on reconnect so the server can
 * replay missed entries.
 *
 * A heartbeat watchdog force-closes and reconnects when no message arrives
 * within HEARTBEAT_TIMEOUT_MS. The server sends an application-level
 * `{"type": "heartbeat"}` data frame every 30s, so 90s of silence means the
 * connection is dead (half-open NAT, sleep/wake, etc.) — the browser won't
 * detect this on its own.
 *
 * NOTE: the server's WebSocket PING frames do NOT count as messages. The
 * browser answers them below the JS API, so `onmessage` never fires for
 * them. Relying on them (as this client used to) tore down healthy idle
 * connections every 90s — a visible redraw in the transcript view.
 *
 * Exposes `createStreamClient(url)` as a factory for tests so each test can
 * spin up a fresh instance; production uses the `streamClient()` singleton.
 */

import type {
  ActivityEvent,
  AskPayload,
  ClientOp,
  EntriesChunkPayload,
  ListsSnapshot,
  ServerEvent,
  StreamClient,
  StreamStatus,
} from '../types/stream'
import type { TranscriptEntry } from '../types'

import { rateLimitedLog, detectLoop } from './diag'

const RECONNECT_BASE_MS = 250
const RECONNECT_MAX_MS = 5000
const HEARTBEAT_TIMEOUT_MS = 90_000
// How long a socket may take to reach OPEN before it is treated as
// dead. The server's 30s ping keeps an established connection alive,
// but a connection that never opens is a failure (e.g. the peer is not
// a WebSocket server) and must not hang forever.
const CONNECT_TIMEOUT_MS = 30_000
// Exponent ceiling for the backoff calc. Past this the delay is already
// pinned at RECONNECT_MAX_MS, and it keeps `reconnectAttempt` from feeding
// an unbounded value into Math.pow during a very long outage.
const RECONNECT_MAX_EXPONENT = 8

type FocusState =
  | { kind: 'none' }
  | { kind: 'focused'; sessionId: string | null; since: string | undefined }

class StreamClientImpl implements StreamClient {
  private url: string | null = null
  private urlPromise: Promise<string> | null = null
  private ws: WebSocket | null = null
  private _status: StreamStatus = 'connecting'
  private focusState: FocusState = { kind: 'none' }
  private lastEntryId: string | null = null
  private _lastServerStartedAt: string | null = null
  private reconnectAttempt = 0
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null
  private heartbeatTimer: ReturnType<typeof setTimeout> | null = null
  // Deadline for the current socket to reach OPEN. Cleared on open,
  // on close, and on error.
  private connectTimer: ReturnType<typeof setTimeout> | null = null
  private closedByUser = false
  private _lastError: string | null = null
  private statusListeners = new Set<(s: StreamStatus) => void>()
  private entryListeners = new Set<(e: TranscriptEntry) => void>()
  private activityListeners = new Set<(sid: string, a: ActivityEvent) => void>()
  private listsListeners = new Set<(snapshot: ListsSnapshot) => void>()
  private askListeners = new Set<(sid: string, ask: AskPayload) => void>()
  private askResolvedListeners = new Set<(sid: string, ask: { id: string; resolution: string }) => void>()
  private agentDefsChangedListeners = new Set<() => void>()
  private skillsChangedListeners = new Set<() => void>()
  private reposChangedListeners = new Set<() => void>()
  private machinesChangedListeners = new Set<() => void>()
  private entriesChunkListeners = new Set<(sessionId: string, chunk: EntriesChunkPayload) => void>()

  constructor(urlOrPromise: string | Promise<string>) {
    if (typeof urlOrPromise === 'string') {
      this.url = urlOrPromise
      this.connect()
    } else {
      this.urlPromise = urlOrPromise
      this.urlPromise.then((url) => {
        this.url = url
        this.urlPromise = null
        if (!this.closedByUser) this.connect()
      })
    }
  }

  get status(): StreamStatus {
    return this._status
  }

  lastError(): string | null {
    return this._lastError
  }

  /** Most recent `serverStartedAt` from a `hello` frame, or null. */
  lastServerStartedAt(): string | null {
    return this._lastServerStartedAt
  }

  focus(sessionId: string | null, since?: string): void {
    this.focusState = { kind: 'focused', sessionId, since }
    if (sessionId === null) {
      this.lastEntryId = null
    }
    if (sessionId !== null && since !== undefined) {
      this.setStatus('replaying')
    }
    this.sendFocus()
  }

  onEntry(cb: (e: TranscriptEntry) => void): () => void {
    this.entryListeners.add(cb)
    return () => {
      this.entryListeners.delete(cb)
    }
  }

  onActivity(cb: (sid: string, a: ActivityEvent) => void): () => void {
    this.activityListeners.add(cb)
    return () => {
      this.activityListeners.delete(cb)
    }
  }

  onLists(cb: (snapshot: ListsSnapshot) => void): () => void {
    this.listsListeners.add(cb)
    return () => {
      this.listsListeners.delete(cb)
    }
  }

  onStatusChange(cb: (s: StreamStatus) => void): () => void {
    this.statusListeners.add(cb)
    return () => {
      this.statusListeners.delete(cb)
    }
  }

  onAsk(cb: (sid: string, ask: AskPayload) => void): () => void {
    this.askListeners.add(cb)
    return () => {
      this.askListeners.delete(cb)
    }
  }

  onAskResolved(cb: (sid: string, ask: { id: string; resolution: string }) => void): () => void {
    this.askResolvedListeners.add(cb)
    return () => {
      this.askResolvedListeners.delete(cb)
    }
  }

  onAgentDefsChanged(cb: () => void): () => void {
    this.agentDefsChangedListeners.add(cb)
    return () => {
      this.agentDefsChangedListeners.delete(cb)
    }
  }

  onSkillsChanged(cb: () => void): () => void {
    this.skillsChangedListeners.add(cb)
    return () => {
      this.skillsChangedListeners.delete(cb)
    }
  }

  onReposChanged(cb: () => void): () => void {
    this.reposChangedListeners.add(cb)
    return () => {
      this.reposChangedListeners.delete(cb)
    }
  }

  onMachinesChanged(cb: () => void): () => void {
    this.machinesChangedListeners.add(cb)
    return () => {
      this.machinesChangedListeners.delete(cb)
    }
  }

  requestEntries(sessionId: string, before: string | null, limit: number): void {
    if (this.ws === null || this.ws.readyState !== WebSocket.OPEN) return
    const op: ClientOp = { op: 'request-entries', sessionId, before, limit }
    try {
      this.ws.send(JSON.stringify(op))
    } catch (e) {
      this._lastError = e instanceof Error ? e.message : 'send failed'
    }
  }

  onEntriesChunk(cb: (sessionId: string, chunk: EntriesChunkPayload) => void): () => void {
    this.entriesChunkListeners.add(cb)
    return () => {
      this.entriesChunkListeners.delete(cb)
    }
  }

  /** The number of consecutive failed connection attempts since the last
   *  successful message. The UI uses this to decide when a disconnect has
   *  become terminal (and should escalate from a banner to a modal). */
  reconnectAttempts(): number {
    return this.reconnectAttempt
  }

  /** Force an immediate reconnection attempt, bypassing the pending
   *  backoff. Used by the "Reconnect now" action in the connection modal.
   *  A no-op after an explicit 'close()'. */
  reconnectNow(): void {
    if (this.closedByUser) return
    if (this.reconnectTimer !== null) {
      clearTimeout(this.reconnectTimer)
      this.reconnectTimer = null
    }
    // Drop the current socket so the new attempt is not confused with it.
    if (this.ws !== null) {
      try { this.ws.close(4000, 'manual reconnect') } catch { /* ignore */ }
      this.ws = null
    }
    this.clearConnectTimer()
    this.connect()
  }

  /** Closes the connection permanently. No further reconnect attempts. */
  close(): void {
    this.closedByUser = true
    if (this.reconnectTimer !== null) {
      clearTimeout(this.reconnectTimer)
      this.reconnectTimer = null
    }
    if (this.heartbeatTimer !== null) {
      clearTimeout(this.heartbeatTimer)
      this.heartbeatTimer = null
    }
    this.clearConnectTimer()
    if (this.ws !== null) {
      try {
        this.ws.close(1000, 'client closed')
      } catch {
        /* ignore */
      }
      this.ws = null
    }
    this.setStatus('closed')
  }

  // ── internals ──────────────────────────────────────────────────────────

  private connect(): void {
    if (this.url === null) {
      // URL not yet discovered (async health check in progress); the
      // constructor's .then() will call connect() once it resolves.
      return
    }
    let sock: WebSocket
    try {
      sock = new WebSocket(this.url)
    } catch (e) {
      // Browsers throw synchronously on some bad URLs. Treat as a fatal error.
      this._lastError = e instanceof Error ? e.message : 'WebSocket construction failed'
      this.setStatus('closed')
      return
    }
    this.ws = sock
    sock.onopen = () => this.handleOpen()
    sock.onmessage = (ev: MessageEvent) => this.handleMessage(ev)
    sock.onclose = (ev: CloseEvent) => this.handleClose(ev)
    sock.onerror = () => this.handleError(sock)
    // A socket that never reaches OPEN is dead (e.g. the peer is not a
    // WebSocket server, or the TCP connection is black-holed). Without a
    // deadline the client waits forever: no error, no retry, no way out.
    this.connectTimer = setTimeout(() => {
      this.connectTimer = null
      if (this.ws !== sock) return
      if (sock.readyState === WebSocket.OPEN) return
      this._lastError = 'connection timed out — the server did not accept the WebSocket'
      try {
        sock.close(4000, 'connect timeout')
      } catch {
        /* ignore */
      }
    }, CONNECT_TIMEOUT_MS)
  }

  private handleOpen(): void {
    this.clearConnectTimer()
    this.setStatus('live')
    this.resetHeartbeat()
    if (this.focusState.kind === 'focused') {
      const since =
        this.lastEntryId !== null && this.focusState.sessionId !== null
          ? this.lastEntryId
          : this.focusState.since
      const stateToSend: FocusState = {
        kind: 'focused',
        sessionId: this.focusState.sessionId,
        since,
      }
      if (stateToSend.sessionId !== null && since !== undefined) {
        this.setStatus('replaying')
      }
      this.sendFocusFrame(stateToSend)
    }
  }

  private sendFocus(): void {
    if (this.focusState.kind !== 'focused') return
    if (this.ws !== null && this.ws.readyState === WebSocket.OPEN) {
      this.sendFocusFrame(this.focusState)
    }
  }

  private sendFocusFrame(fs: FocusState): void {
    if (fs.kind !== 'focused') return
    if (this.ws === null || this.ws.readyState !== WebSocket.OPEN) return
    const op: ClientOp =
      fs.sessionId === null
        ? { op: 'focus', sessionId: null }
        : fs.since !== undefined
          ? { op: 'focus', sessionId: fs.sessionId, since: fs.since }
          : { op: 'focus', sessionId: fs.sessionId }
    try {
      this.ws.send(JSON.stringify(op))
    } catch (e) {
      this._lastError = e instanceof Error ? e.message : 'send failed'
    }
  }

  private handleMessage(ev: MessageEvent): void {
    this.resetHeartbeat()
    let parsed: unknown
    try {
      parsed = JSON.parse(typeof ev.data === 'string' ? ev.data : String(ev.data))
    } catch {
      return
    }
    if (parsed === null || typeof parsed !== 'object' || !('type' in parsed)) return
    // First server frame after (re)connect is evidence the connection is healthy.
    this.reconnectAttempt = 0
    const event = parsed as ServerEvent
    detectLoop('WS.msg', 200, 30)
    rateLimitedLog('WS.msg', 1000, (c) => `type=${event.type}${c > 0 ? ` (+${c} suppressed)` : ""}`)
    switch (event.type) {
      case 'hello':
        this._lastServerStartedAt = event.serverStartedAt
        break
      case 'heartbeat':
        // Application-level keep-alive. The watchdog was already reset by
        // handleMessage(); do NOT notify any listener — a heartbeat carries
        // no state, and waking React on it would re-render the transcript
        // for nothing (the exact periodic redraw this frame exists to
        // prevent).
        break
      case 'entry': {
        this.lastEntryId = event.entry.id
        if (
          this.focusState.kind === 'focused' &&
          this.focusState.sessionId !== null &&
          this.focusState.sessionId === event.sessionId
        ) {
          for (const cb of this.entryListeners) cb(event.entry)
        }
        break
      }
      case 'entry-update': {
        if (
          this.focusState.kind === 'focused' &&
          this.focusState.sessionId === event.sessionId
        ) {
          for (const cb of this.entryListeners) cb({ ...event.entry, streaming: true })
        }
        break
      }
      case 'activity':
        for (const cb of this.activityListeners) cb(event.sessionId, event.activity)
        break
      case 'lists':
        for (const cb of this.listsListeners) cb(event)
        break
      case 'ask':
        if (
          this.focusState.kind === 'focused' &&
          this.focusState.sessionId === event.sessionId
        ) {
          for (const cb of this.askListeners) cb(event.sessionId, event.ask)
        }
        break
      case 'ask_resolved':
        if (
          this.focusState.kind === 'focused' &&
          this.focusState.sessionId === event.sessionId
        ) {
          for (const cb of this.askResolvedListeners) cb(event.sessionId, event.ask)
        }
        break
      case 'agent-defs-changed':
        for (const cb of this.agentDefsChangedListeners) cb()
        break
      case 'skills-changed':
        for (const cb of this.skillsChangedListeners) cb()
        break
      case 'repos-changed':
        for (const cb of this.reposChangedListeners) cb()
        break
      case 'machines-changed':
        for (const cb of this.machinesChangedListeners) cb()
        break
      case 'entries-chunk': {
        const chunk: EntriesChunkPayload = {
          entries: event.entries,
          hasMore: event.hasMore,
          totalCount: event.totalCount,
          requestBefore: event.requestBefore,
        }
        for (const cb of this.entriesChunkListeners) cb(event.sessionId, chunk)
        break
      }
      case 'replay-end':
        if (
          this.focusState.kind === 'focused' &&
          this.focusState.sessionId === event.sessionId
        ) {
          if (event.lastReplayedEntryId !== null) {
            this.lastEntryId = event.lastReplayedEntryId
          }
          this.setStatus('live')
        }
        break
      case 'overflow':
        this._lastError = 'Server queue overflow — please refresh'
        break
      case 'error':
        this._lastError = `${event.code}: ${event.message}`
        break
      default:
        // Forward-compat: ignore unknown event types.
        break
    }
  }

  private handleClose(ev: CloseEvent): void {
    if (this.heartbeatTimer !== null) {
      clearTimeout(this.heartbeatTimer)
      this.heartbeatTimer = null
    }
    this.clearConnectTimer()
    if (this.closedByUser) {
      this.setStatus('closed')
      return
    }
    if (!ev.wasClean) {
      if (ev.reason) {
        this._lastError = ev.reason
      } else if (this._lastError === null) {
        this._lastError = `connection closed (code ${ev.code})`
      }
    }
    this.ws = null
    this.setStatus('reconnecting')
    this.scheduleReconnect()
  }

  private scheduleReconnect(): void {
    // Idempotent: a socket error is often followed by a close event, and
    // both paths schedule a reconnect. Clearing the pending timer keeps
    // a single live timer (and therefore a single retry).
    if (this.reconnectTimer !== null) {
      clearTimeout(this.reconnectTimer)
      this.reconnectTimer = null
    }
    if (this.closedByUser) return
    const attempt = this.reconnectAttempt
    this.reconnectAttempt += 1
    const expo = Math.min(
      RECONNECT_BASE_MS * Math.pow(2, Math.min(attempt, RECONNECT_MAX_EXPONENT)),
      RECONNECT_MAX_MS,
    )
    const jitterFloor = expo * 0.5
    const delay = jitterFloor + Math.random() * (expo - jitterFloor)
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null
      if (this.closedByUser) return
      this.connect()
    }, delay)
  }

  /** Handle a socket error. The browser fires `onerror` for a failed
   *  connection, and `onclose` usually follows — but NOT always: against
   *  a peer that is not a WebSocket server, `onerror` fires and
   *  `onclose` never does, leaving `readyState` at CONNECTING forever.
   *
   *  The historical implementation treated `onerror` as a no-op on the
   *  assumption that "onerror always precedes onclose; we let close
   *  handle the bookkeeping". When that assumption broke, the client
   *  never retried and never reported the failure — the transcript just
   *  silently stopped updating.
   *
   *  So: schedule the reconnect HERE rather than waiting for a close
   *  that may never come. `scheduleReconnect` is idempotent, so a
   *  subsequent `onclose` does not double-schedule. */
  private handleError(sock: WebSocket): void {
    if (this.closedByUser) return
    // A stale socket (superseded by a newer connection) must not
    // disturb the current one.
    if (this.ws !== sock) return
    if (this._lastError === null) {
      this._lastError = 'connection error — the server may not be reachable'
    }
    this.clearConnectTimer()
    this.ws = null
    this.setStatus('reconnecting')
    this.scheduleReconnect()
  }

  private setStatus(s: StreamStatus): void {
    if (this._status === s) return
    this._status = s
    for (const cb of this.statusListeners) cb(s)
  }

  /** Clear the connect-deadline timer, if one is pending. */
  private clearConnectTimer(): void {
    if (this.connectTimer !== null) {
      clearTimeout(this.connectTimer)
      this.connectTimer = null
    }
  }

  /** Reset the heartbeat watchdog. Called on every received message (data
   *  frame or ping). If no message arrives within HEARTBEAT_TIMEOUT_MS,
   *  the connection is considered dead and force-closed so reconnect fires. */
  private resetHeartbeat(): void {
    if (this.heartbeatTimer !== null) {
      clearTimeout(this.heartbeatTimer)
    }
    this.heartbeatTimer = setTimeout(() => {
      this.heartbeatTimer = null
      if (this.closedByUser) return
      // The server's 30s ping should keep this from firing. 90s of silence
      // means the connection is half-open (NAT timeout, sleep/wake, etc.)
      // and the browser hasn't noticed. Force-close so onclose fires and
      // the reconnect logic kicks in.
      this._lastError = 'heartbeat timeout — connection appears dead'
      if (this.ws !== null) {
        try { this.ws.close(4000, 'heartbeat timeout') } catch { /* ignore */ }
      }
    }, HEARTBEAT_TIMEOUT_MS)
  }
}

/** Factory used by tests; production uses the shared `streamClient` singleton. */
export function createStreamClient(url: string): StreamClient & { close(): void } {
  return new StreamClientImpl(url)
}

/**
 * Build the default WS URL from the current page.
 *
 * The gateway serves the WebSocket stream on the SAME port as the HTTP
 * API, so the normal case is simply the page's own origin — no port
 * discovery, no second listener, nothing to collide with.
 *
 * `/api/health` still reports `wsPort`, and it is used as a fallback: a
 * server that still runs the WS on a separate port (or a build served from
 * a different host than the API) is honoured. `VITE_WS_PORT` remains the
 * last-resort fallback for dev servers with no health endpoint.
 *
 * Uses `wss:` on https pages and `ws:` on http pages.
 */
async function discoverStreamUrl(): Promise<string> {
  const fallbackPort = import.meta.env.VITE_WS_PORT ?? '8081'
  if (typeof window === 'undefined') return `ws://localhost:${fallbackPort}/`
  const proto = window.location.protocol === 'https:' ? 'wss:' : 'ws:'
  // The dev server forwards the stream under /api to the gateway.
  if (import.meta.env.DEV) return `${proto}//${window.location.host}/api/stream`
  const host = window.location.hostname
  // Default to the page's own port — that is where the gateway serves the
  // WS stream.
  let wsPort = window.location.port
  try {
    const res = await fetch('/api/health')
    if (res.ok) {
      const data = await res.json() as { wsPort?: number }
      if (typeof data.wsPort === 'number' && data.wsPort > 0) {
        wsPort = String(data.wsPort)
      }
    }
  } catch {
    // Health endpoint unreachable — keep the page's own port.
  }
  if (!wsPort) wsPort = fallbackPort
  return `${proto}//${host}:${wsPort}/`
}

// ── Test drivers ──────────────────────────────────────────────────────────
//
// These let a test drive the WS the way the backend does: deliver an
// entry frame, or signal turn completion. They are no-ops in production
// (the real client cannot inject server frames) and are only meaningful
// in a test that mocks this module.

/** Deliver a transcript entry as if the server had broadcast it. */
export const pushWsEntry = (_entry: unknown): void => {}

/** Deliver an activity frame (e.g. turn completion) for a session. */
export const pushWsActivity = (_sessionId: string, _activity: unknown): void => {}

let _instance: (StreamClient & { close(): void }) | null = null

/**
 * Shared singleton — lazily constructed on first access. The WS URL is
 * discovered from `/api/health` at runtime (with a build-time env var
 * fallback), so the frontend never needs a `VITE_WS_PORT` that matches
 * the server's `ws_port` config. Synchronous: the `StreamClientImpl`
 * constructor starts an async URL discovery and connects once resolved.
 */
export function streamClient(): StreamClient {
  if (_instance === null) {
    _instance = new StreamClientImpl(discoverStreamUrl())
  }
  return _instance
}
