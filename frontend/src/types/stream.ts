// Wire-protocol TypeScript types for the Seal live-stream WebSocket.
// Rebuilt against Seal's gateway (Seal.Gateway.Stream + StreamBroker).
//
// The server emits typed event envelopes (discriminated by `type`) so the
// client can dispatch reliably; the client emits `op`-discriminated frames.
// Keeping the two discriminants distinct guards against accidental
// cross-dispatch during refactors.

import type { HarnessActivity, SessionInfo, SessionStatus, TranscriptEntry } from '../types'

// ── Server → Client ─────────────────────────────────────────────────────

export interface HelloEvent {
  type: 'hello'
  /** Protocol version marker; bump on breaking wire changes. */
  protocolVersion: 'v1'
  /** ISO-8601 timestamp; clients use changes here to detect server restarts. */
  serverStartedAt: string
}

export interface EntryEvent {
  type: 'entry'
  sessionId: string
  entry: TranscriptEntry
}

/** Application-level keep-alive, sent by the server every 30s.
 *
 *  WebSocket PING frames are invisible to browser JavaScript: the browser
 *  answers them below the JS API and `onmessage` never fires. A client that
 *  watched only for data frames therefore could not tell a healthy idle
 *  connection from a dead one, and tore down a perfectly good connection
 *  every 90s (heartbeat watchdog) — which the transcript view showed as a
 *  periodic redraw: the connection banner appearing, then the whole chat
 *  re-rendering. This frame is what keeps the watchdog fed. It carries no
 *  state: consumers must NOT re-render on it. */
export interface HeartbeatEvent {
  type: 'heartbeat'
}

/** Emitted when a streaming entry's payload grows. The entry already exists in
 *  the transcript (same id); consumers should replace it in place. */
export interface EntryUpdateEvent {
  type: 'entry-update'
  sessionId: string
  entry: TranscriptEntry
}

/** `SessionMeta` shape as emitted by the Haskell backend's `ToJSON SessionMeta`
 *  (snake_case fields), carried on the activity stream. */
export interface StreamSessionMeta {
  id: string
  agent?: string
  runtime: string
  model: string
  channel: string
  created_at: string
  last_active: string
}

export type ActivityEvent =
  | { kind: 'entry-at'; timestamp: string }
  | { kind: 'harness-status'; status: HarnessActivity }
  | { kind: 'session-created'; session: StreamSessionMeta }
  | { kind: 'reply-delivered'; timestamp: string }
  | { kind: 'tool-call'; tool: string; input: string }
  /** A turn died. Carries only the plain-language headline and the reference
   *  id -- never the cause, which is withheld from every surface that could
   *  leave the machine (see Seal.Transcript.TurnFailure). */
  | { kind: 'turn-error'; headline: string; ref: string; timestamp?: string }

export interface ActivityEnvelope {
  type: 'activity'
  sessionId: string
  activity: ActivityEvent
}

export interface ReplayEndEvent {
  type: 'replay-end'
  sessionId: string
  lastReplayedEntryId: string | null
}

export interface OverflowEvent {
  type: 'overflow'
}

export type StreamErrorCode =
  | 'invalid-op'
  | 'invalid-frame'
  | 'session-not-found'
  | 'frame-too-large'
  | 'replay-failed'
  | 'replay-aborted'
  | 'internal'

export interface ErrorEvent {
  type: 'error'
  code: StreamErrorCode
  message: string
}

export interface ListsEvent {
  type: 'lists'
  tabs: unknown[]               // raw wire tabs (snake_case) — mapped at the useListsStream boundary
  recentSessions: SessionInfo[]
  archivedSessions: SessionInfo[]
  /** Sessions backing an open tab. Deduped out of `recentSessions` above. */
  tabSessions: SessionInfo[]
  /** Session ids the backend reports are currently in a @thinking@ turn
   *  (the broker's in-memory set). Used by the frontend to hydrate the
   *  sidebar on (re)connect/refresh so a mid-turn tab does not blank to
   *  Idle before the next harness-status event arrives. Tolerant of
   *  older servers that omit the field. */
  thinkingSessionIds?: string[]
}

/** A pending human-confirmation question from an Untrusted opcode (SHELL_EXEC,
 *  BIN_EXEC, etc.) under Supervised autonomy, or from ASK_HUMAN. The agent
 *  loop is blocked until the human answers via POST .../questions/:qid/answer
 *  or cancels via POST .../questions/:qid/cancel. `options` is present when
 *  ASK_HUMAN offered discrete choices (the frontend renders one button per
 *  option + an "Other" textarea); absent for open-ended questions + the
 *  confirmation gate. */
export interface AskPayload {
  id: string
  question: string
  options?: import('../hooks/useApi').QuestionOption[]
  meta?: unknown
}

export interface AskEvent {
  type: 'ask'
  sessionId: string
  ask: AskPayload
}

/** A pending question was answered or cancelled; the frontend should dismiss
 *  its prompt UI. `resolution` is "answered" or "cancelled". */
export interface AskResolvedEvent {
  type: 'ask_resolved'
  sessionId: string
  ask: { id: string; resolution: string }
}

export interface AgentDefsChangedEvent {
  type: 'agent-defs-changed'
}

export interface SkillsChangedEvent {
  type: 'skills-changed'
}

export interface ReposChangedEvent {
  type: 'repos-changed'
}

export interface MachinesChangedEvent {
  type: 'machines-changed'
}

/** A chunk of transcript entries delivered in response to a `request-entries`
 *  op. `totalCount` is optional — it is omitted in the error path so the
 *  client can preserve the last known value. */
export interface EntriesChunkPayload {
  entries: TranscriptEntry[]
  /** Omitted by the backend's error frame (the catch handler sends only
   *  `entries: []` and `requestBefore`). The client treats `undefined` as
   *  "no window information" rather than "no older entries". */
  hasMore?: boolean
  totalCount?: number
  requestBefore: string | null
}

/** `entries-chunk` server event — carries a chunk of older transcript entries
 *  in response to a client `request-entries` op. */
export interface EntriesChunkEvent {
  type: 'entries-chunk'
  sessionId: string
  entries: TranscriptEntry[]
  hasMore?: boolean
  totalCount?: number
  requestBefore: string | null
}

/** Result of a jump-to-top/bottom action.
 *  - `requested`: a WS request was sent; the scroll applies when the chunk
 *    arrives.
 *  - `applied`: a pinned chunk with different entries was dispatched; the
 *    next render/effect applies the scroll.
 *  - `unchanged`: the pinned chunk is the same array reference as the
 *    current entries, so no re-render will happen — the caller must scroll
 *    directly.
 *  - `unavailable`: no focused session. */
export type LoadResult = 'requested' | 'applied' | 'unchanged' | 'unavailable'

export type ServerEvent =
  | HelloEvent
  | HeartbeatEvent
  | EntryEvent
  | EntryUpdateEvent
  | ActivityEnvelope
  | ReplayEndEvent
  | OverflowEvent
  | ErrorEvent
  | ListsEvent
  | AskEvent
  | AskResolvedEvent
  | AgentDefsChangedEvent
  | SkillsChangedEvent
  | ReposChangedEvent
  | MachinesChangedEvent
  | EntriesChunkEvent

// ── Client → Server ────────────────────────────────────────────────────

export type ClientOp =
  | { op: 'focus'; sessionId: string | null }
  | { op: 'focus'; sessionId: string; since: string }
  | { op: 'request-entries'; sessionId: string; before: string | null; limit: number }

// ── Stream client + hook contracts ──────────────────────────────────────

/** The number of consecutive failed connection attempts after which the UI
 *  escalates from the non-modal connection banner to the "live updates
 *  unavailable" modal. At the current backoff (250ms -> 5s) this is roughly
 *  30-40s of trying: long enough to ride out a brief gateway restart, short
 *  enough that a user waiting on a reply is not left staring at a spinner. */
export const WS_RECONNECT_ALERT_THRESHOLD = 10

export type StreamStatus =
  | 'connecting'
  | 'live'
  | 'reconnecting'
  | 'replaying'
  | 'closed'

/** One accordion section of the sidebar: a parking status plus its sessions,
 *  in `SETTABLE_STATUSES` order with empty groups omitted by the server. */
export interface StatusSection {
  status: SessionStatus
  sessions: SessionInfo[]
}

export interface ListsSnapshot {
  tabs: unknown[]
  recentSessions: SessionInfo[]
  archivedSessions: SessionInfo[]
  tabSessions: SessionInfo[]
  /** Non-recent parking groups. Optional so the SPA still works against an
   *  older server that omits the field. */
  statusSections?: StatusSection[]
  thinkingSessionIds?: string[]
}

export interface StreamClient {
  /** Current connection status. */
  readonly status: StreamStatus
  /** Focus a session (optionally requesting replay from `since`). */
  focus(sessionId: string | null, since?: string): void
  /** Subscribe to entries for the currently-focused session. */
  onEntry(cb: (e: TranscriptEntry) => void): () => void
  /** Subscribe to activity events for ALL sessions. */
  onActivity(cb: (sessionId: string, a: ActivityEvent) => void): () => void
  /** Subscribe to sidebar list snapshots (tabs + sessions). */
  onLists(cb: (snapshot: ListsSnapshot) => void): () => void
  /** Subscribe to status changes. */
  onStatusChange(cb: (s: StreamStatus) => void): () => void
  /** Subscribe to pending human-confirmation questions (ASK_HUMAN / Untrusted opcode gate). */
  onAsk(cb: (sessionId: string, ask: AskPayload) => void): () => void
  /** Subscribe to question-resolved events (answer delivered or cancelled). */
  onAskResolved(cb: (sessionId: string, ask: { id: string; resolution: string }) => void): () => void
  /** Subscribe to agent-defs-changed invalidation signals (re-fetch /api/agents). */
  onAgentDefsChanged(cb: () => void): () => void
  /** Subscribe to skills-changed invalidation signals (re-fetch /api/skills). */
  onSkillsChanged(cb: () => void): () => void
  /** Subscribe to repos-changed invalidation signals (re-fetch /api/repos). */
  onReposChanged(cb: () => void): () => void
  /** Subscribe to machines-changed invalidation signals (re-fetch /api/machines). */
  onMachinesChanged(cb: () => void): () => void
  /** Last error message, or null when no terminal error has occurred. */
  lastError(): string | null
  /** The number of consecutive failed connection attempts since the last
   *  successful message. Used to decide when a disconnect has become
   *  terminal and should escalate from a banner to a modal. */
  reconnectAttempts(): number
  /** Force an immediate reconnection attempt, bypassing the pending
   *  backoff. A no-op after an explicit 'close()'. */
  reconnectNow(): void
  /** Request a chunk of transcript entries from the server. */
  requestEntries(sessionId: string, before: string | null, limit: number): void
  /** Subscribe to entries-chunk events. */
  onEntriesChunk(cb: (sessionId: string, chunk: EntriesChunkPayload) => void): () => void
}

export interface SessionActivityState {
  harness: HarnessActivity | null
  /** Count of entries since last focus or since mount. */
  unread: number
  /** ISO timestamp of most recent entry, or null. */
  lastEntryAt: string | null
  /** ISO timestamp the session was last "seen" by the user: either the
   *  user focused the session in the web UI, or the backend reported the
   *  last assistant reply was delivered to a subscribed chat channel
   *  (Signal/Telegram/CLI). The tab status indicator uses this to
   *  distinguish Idle Unread (LLM idle, last assistant entry newer than
   *  seenAt) from Idle Read. null until the first seen signal arrives. */
  seenAt: string | null
  /** The tool currently being executed (from the `tool-call` activity
   *  event), or null when no tool is running. The frontend renders this
   *  alongside the thinking indicator so the user can see what the agent
   *  is doing during long-running tool calls (e.g. SHELL_EXEC running
   *  `make lint` inside `nix develop`). */
  toolCall: { tool: string; input: string } | null
  /** A `turn-error` activity arrived and no successful turn has completed
   *  since. Drives the sidebar's failed state so a dead turn is visible when
   *  the tab is NOT focused. Cleared on focus and on the next successful
   *  turn (a `harness-status: idle` after a `thinking`), so it never becomes
   *  a permanent marker. */
  failed?: boolean
  /** The reference id of the most recent failure, for the tab's title/aria
   *  description. Absent when `failed` is falsy. */
  failedRef?: string
}

export interface UseTranscriptStream {
  entries: TranscriptEntry[]
  status: StreamStatus
  lastError: string | null
  /** Consecutive failed connection attempts since the last successful
   *  message. At or above 'WS_RECONNECT_ALERT_THRESHOLD' the UI escalates
   *  from the connection banner to the "live updates unavailable" modal. */
  reconnectAttempts: number
  /** Force an immediate reconnection attempt, bypassing the pending
   *  backoff. Wired to the modal's "Reconnect now" action. */
  reconnectNow: () => void
  /** Pending human-confirmation questions (Untrusted opcode gate or ASK_HUMAN). */
  pendingQuestions: import('../hooks/useApi').PendingQuestion[]
  /** True until the first HTTP seed fetch completes. The WS stream hook is
   *  now the SOLE source of transcript entries (the duplicate `useTranscript`
   *  fetch was removed to avoid two concurrent 257KB fetches on every tab
   *  click), so `loading` is derived from the seed-fetch state. */
  loading: boolean
  /** Force a re-seed. Bumps the internal `refreshCount` which re-runs the
   *  HTTP seed fetch. The WS stream delivers new entries live, so a
   *  re-seed is a consistency check rather than the live path. */
  refresh: () => void
  /** Older entries exist on disk; initialized false. */
  hasMore: boolean
  /** Total entries; initialized 0. */
  totalCount: number
  /** Fetching older entries; initialized false. */
  loadingMore: boolean
  /** Trigger to load the next chunk of older entries. */
  loadOlder: () => void
  /** Jump to the oldest entries. See 'LoadResult' for the return value. */
  loadFromBeginning: () => LoadResult
  /** Jump to the newest entries (scroll-to-bottom button). Re-requests the
   *  latest N entries from the backend, replacing whatever is currently
   *  loaded. */
  loadLatest: () => LoadResult
  /** True when the loaded entries include the latest (tail) entries —
   *  i.e. the user is viewing the newest end of the transcript. False
   *  after `loadFromBeginning` (oldest entries loaded, latest not in
   *  view). Used by the UI to decide whether scroll-to-bottom should
   *  trigger a `loadLatest` fetch. */
  isViewingLatest: boolean
}

export interface UseSessionActivityStream {
  sessions: Record<string, SessionActivityState>
  status: StreamStatus
  lastError: string | null
}
