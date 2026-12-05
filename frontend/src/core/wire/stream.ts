/**
 * Frames on the gateway's live stream, and the one message the client sends.
 * `decodeFrame` returns null for anything it can't use: text that isn't
 * JSON, an unknown frame type, an unknown activity kind, or a damaged frame.
 * It never throws.
 */

import { fail, isNonEmptyString, isObj, ok, strOrNull, type Decoded, type Obj } from './check'
import { decodeEntry, decodeEntryList, type WireEntry } from './entry'

export type TurnState = 'starting' | 'running' | 'stopping' | 'ended'

export type Activity =
  | { kind: 'entry-at'; timestamp: string }
  | { kind: 'harness-status'; status: string }
  | { kind: 'session-created'; session: Obj & { id: string } }
  | { kind: 'reply-delivered'; timestamp: string }
  | { kind: 'tool-call'; tool: string; input: string }
  /** Only the headline and the reference; the cause never leaves the server. */
  | { kind: 'turn-error'; headline: string; ref: string; timestamp: string | null }
  | { kind: 'turn'; turnId: string; state: TurnState; outcome: string | null }
  | { kind: 'needs-you'; questions: number; approvals: number }

export type AskOption = { label: string; description?: string }
export type Ask = { id: string; question: string; options: AskOption[]; kind: string | null }

/** Session records stay raw here; the session list decodes their fields. */
export type ListsFrame = {
  type: 'lists'
  tabs: unknown[]
  recentSessions: (Obj & { id: string })[]
  archivedSessions: (Obj & { id: string })[]
  tabSessions: (Obj & { id: string })[]
  /**
   * Every session grouped by the status a person set on it (`[{status,
   * sessions}]`, in status order, empty groups left out). The rail groups from
   * this and only this, so a frame that dropped it would empty the rail after
   * one message; absent from older servers, and then `[]`.
   */
  statusSections: StatusSectionFrame[]
  /** Sessions with a turn under way, waiting for a person or not. */
  workingSessionIds: string[]
  /** Sessions whose last turn failed; missing from older servers. */
  failedSessionIds: string[]
  /** Sessions waiting for a person; missing from older servers. */
  needsYouSessionIds: string[]
}

/** One status group of a `lists` frame; its sessions stay raw like the others. */
export type StatusSectionFrame = { status: string; sessions: (Obj & { id: string })[] }

/** A session event's number: counts that session's events since the server started. */
export type Seq = { seq?: number }

export type HealthOverall = 'ok' | 'attention' | 'unknown'

/** The health summary changed: the worst state, how many checks need attention, and the reason codes. */
export type HealthFrame = { type: 'health'; overall: HealthOverall; attention: number; reasons: string[] }

export type Frame =
  /**
   * `bootId` changes when the server restarts; null from a server that doesn't send it.
   * `features`: what the server offers, when it says.
   */
  | { type: 'hello'; serverStartedAt: string; bootId: string | null; features?: string[] }
  | { type: 'heartbeat' }
  | ListsFrame
  | ({ type: 'activity'; sessionId: string; activity: Activity } & Seq)
  | ({ type: 'entry'; sessionId: string; entry: WireEntry } & Seq)
  /** The live reply so far. `turnText` is every reply of the turn, when sent. */
  | ({ type: 'entry-update'; sessionId: string; entry: WireEntry; turnText: string | null } & Seq)
  | ({ type: 'ask'; sessionId: string; ask: Ask } & Seq)
  /**
   * A line Seal says in the session that is not part of its transcript,
   * e.g. that it pinned a machine's host key. It arrives as an entry with
   * only `id`, `role` and `content`, and is not stored.
   */
  | ({ type: 'notice'; sessionId: string; id: string; text: string } & Seq)
  | ({ type: 'ask_resolved'; sessionId: string; askId: string; resolution: string } & Seq)
  /** `resync`: the replay may have left entries out, so the session must be reloaded. */
  | { type: 'replay-end'; sessionId: string; lastReplayedEntryId: string | null; resync: boolean }
  /**
   * The answer to a focus that carried `afterSeq`: the session's current
   * event number, and whether the client missed any event (or the server
   * restarted) and must reload the session.
   */
  | { type: 'sync'; sessionId: string; bootId: string; seq: number; resync: boolean }
  | {
      type: 'entries-chunk'
      sessionId: string
      entries: WireEntry[]
      hasMore: boolean | null
      totalCount: number | null
      requestBefore: string | null
    }
  | { type: 'changed'; what: 'agent-defs' | 'skills' | 'repos' | 'access' | 'schedules' | 'attachments' | 'channels' | 'secrets' | 'providers' | 'machines' }
  | { type: 'overflow' }
  | HealthFrame
  | { type: 'error'; code: string | null; message: string }

/**
 * The focus message: stream this session's entries, replaying after `since`.
 * With `position` (the server's restart id and the last event number this
 * client applied for the session), the server answers with `sync`. Without a
 * restart id the server always says to resync. With `previewBytes`, the
 * server shortens long tool results it sends on this connection to that many
 * bytes; a focus without it gets them whole.
 */
export function focusMessage(
  sessionId: string,
  since?: string,
  position?: { bootId: string | null; afterSeq: number },
  previewBytes?: number,
): string {
  return JSON.stringify({
    op: 'focus',
    sessionId,
    ...(since === undefined ? {} : { since }),
    ...(position === undefined ? {} : { ...(position.bootId === null ? {} : { bootId: position.bootId }), afterSeq: position.afterSeq }),
    ...(previewBytes === undefined ? {} : { previewBytes }),
  })
}

export function decodeFrame(text: string): Frame | null {
  let v: unknown
  try {
    v = JSON.parse(text)
  } catch {
    return null
  }
  if (!isObj(v)) return null
  const r = decodeFrameValue(v)
  return r.ok ? r.value : null
}

function decodeFrameValue(v: Obj): Decoded<Frame> {
  const type = v.type
  switch (type) {
    case 'hello': {
      const bootId = strOrNull(v.bootId)
      if (typeof v.serverStartedAt !== 'string' || bootId === undefined) return fail('hello')
      const features = v.features
      if (features === undefined) return ok({ type, serverStartedAt: v.serverStartedAt, bootId })
      return isStrings(features) ? ok({ type, serverStartedAt: v.serverStartedAt, bootId, features }) : fail('hello features')
    }
    case 'health': {
      const overall = v.overall
      if (overall !== 'ok' && overall !== 'attention' && overall !== 'unknown') return fail('health overall')
      if (!isCount(v.attention) || !isStrings(v.reasons)) return fail('health')
      return ok({ type, overall, attention: v.attention, reasons: v.reasons })
    }
    case 'heartbeat':
    case 'overflow':
      return ok({ type })
    case 'agent-defs-changed':
      return ok({ type: 'changed', what: 'agent-defs' })
    case 'skills-changed':
      return ok({ type: 'changed', what: 'skills' })
    case 'repos-changed':
      return ok({ type: 'changed', what: 'repos' })
    case 'providers-changed':
      return ok({ type: 'changed', what: 'providers' })
    case 'secrets-changed':
      return ok({ type: 'changed', what: 'secrets' })
    case 'channels-changed':
      return ok({ type: 'changed', what: 'channels' })
    case 'attachments-changed':
      return ok({ type: 'changed', what: 'attachments' })
    case 'schedules-changed':
      return ok({ type: 'changed', what: 'schedules' })
    case 'access-changed':
      return ok({ type: 'changed', what: 'access' })
    case 'machines-changed':
      return ok({ type: 'changed', what: 'machines' })
    case 'lists':
      return decodeLists(v)
    case 'error': {
      const code = strOrNull(v.code)
      if (code === undefined || typeof v.message !== 'string') return fail('error')
      return ok({ type, code, message: v.message })
    }
  }
  // Every remaining frame belongs to one session.
  const sessionId = v.sessionId
  if (!isNonEmptyString(sessionId)) return fail('sessionId')
  const r = decodeSessionFrame(v, sessionId)
  if (!r.ok || v.seq === undefined || v.seq === null) return r
  if (!isCount(v.seq)) return fail('seq')
  switch (r.value.type) {
    case 'activity':
    case 'entry':
    case 'entry-update':
    case 'notice':
    case 'ask':
    case 'ask_resolved':
      return ok({ ...r.value, seq: v.seq })
  }
  return r
}

function decodeSessionFrame(v: Obj, sessionId: string): Decoded<Frame> {
  const type = v.type
  switch (type) {
    case 'activity': {
      const activity = decodeActivity(v.activity)
      return activity === null ? fail('activity') : ok({ type, sessionId, activity })
    }
    case 'entry': {
      const e = decodeEntry(v.entry)
      if (e.ok) return ok({ type, sessionId, entry: e.value })
      const n = v.entry
      // A notice has no direction; an entry with a damaged one stays damaged.
      if (isObj(n) && n.direction === undefined && isNonEmptyString(n.id) && n.role === 'assistant' && isNonEmptyString(n.content)) {
        return ok({ type: 'notice', sessionId, id: n.id, text: n.content })
      }
      return e
    }
    case 'entry-update': {
      const e = decodeEntry(v.entry)
      if (!e.ok) return e
      const turnText = isObj(v.entry) ? strOrNull(v.entry.turnText) : null
      if (turnText === undefined) return fail('turnText')
      return ok({ type, sessionId, entry: e.value, turnText })
    }
    case 'ask': {
      const ask = decodeAsk(v.ask)
      return ask === null ? fail('ask') : ok({ type, sessionId, ask })
    }
    case 'ask_resolved': {
      const a = v.ask
      if (!isObj(a) || !isNonEmptyString(a.id) || typeof a.resolution !== 'string') return fail('ask_resolved')
      return ok({ type, sessionId, askId: a.id, resolution: a.resolution })
    }
    case 'replay-end': {
      const last = strOrNull(v.lastReplayedEntryId)
      const resync = v.resync ?? false
      if (last === undefined || typeof resync !== 'boolean') return fail('replay-end')
      return ok({ type, sessionId, lastReplayedEntryId: last, resync })
    }
    case 'sync': {
      const { bootId, seq, resync } = v
      if (!isNonEmptyString(bootId) || !isCount(seq) || typeof resync !== 'boolean') return fail('sync')
      return ok({ type, sessionId, bootId, seq, resync })
    }
    case 'entries-chunk': {
      const requestBefore = strOrNull(v.requestBefore)
      const hasMore = v.hasMore ?? null
      const totalCount = v.totalCount ?? null
      if (requestBefore === undefined) return fail('requestBefore')
      if (hasMore !== null && typeof hasMore !== 'boolean') return fail('hasMore')
      if (totalCount !== null && typeof totalCount !== 'number') return fail('totalCount')
      const list = decodeEntryList(v.entries)
      if (list.rejected > 0) return fail('entries')
      return ok({ type, sessionId, entries: list.entries, hasMore, totalCount, requestBefore })
    }
  }
  return fail('unknown frame type')
}

function decodeActivity(a: unknown): Activity | null {
  if (!isObj(a)) return null
  const s = (k: string) => (typeof a[k] === 'string' ? (a[k] as string) : null)
  switch (a.kind) {
    case 'entry-at':
    case 'reply-delivered': {
      const timestamp = s('timestamp')
      return timestamp === null ? null : { kind: a.kind, timestamp }
    }
    case 'harness-status': {
      const status = s('status')
      return status === null ? null : { kind: a.kind, status }
    }
    case 'tool-call': {
      const tool = s('tool')
      const input = s('input')
      return tool === null || input === null ? null : { kind: a.kind, tool, input }
    }
    case 'turn-error': {
      const headline = s('headline')
      const ref = s('ref')
      const timestamp = strOrNull(a.timestamp)
      if (headline === null || ref === null || timestamp === undefined) return null
      return { kind: a.kind, headline, ref, timestamp }
    }
    case 'turn': {
      const turnId = s('turnId')
      const state = s('state')
      const outcome = strOrNull(a.outcome)
      if (turnId === null || outcome === undefined) return null
      if (state !== 'starting' && state !== 'running' && state !== 'stopping' && state !== 'ended') return null
      return { kind: a.kind, turnId, state, outcome }
    }
    case 'needs-you': {
      const { questions, approvals } = a
      return typeof questions === 'number' && typeof approvals === 'number' ? { kind: a.kind, questions, approvals } : null
    }
    case 'session-created': {
      const session = a.session
      return isObj(session) && isNonEmptyString(session.id)
        ? { kind: a.kind, session: session as Obj & { id: string } }
        : null
    }
  }
  return null
}

function decodeAsk(a: unknown): Ask | null {
  if (!isObj(a) || !isNonEmptyString(a.id) || typeof a.question !== 'string') return null
  const kind = strOrNull(a.kind)
  if (kind === undefined) return null
  const rawOptions = a.options ?? []
  if (!Array.isArray(rawOptions)) return null
  const options: AskOption[] = []
  for (const o of rawOptions) {
    if (!isObj(o) || typeof o.label !== 'string') return null
    if (o.description !== undefined && o.description !== null && typeof o.description !== 'string') return null
    options.push(typeof o.description === 'string' ? { label: o.label, description: o.description } : { label: o.label })
  }
  return { id: a.id, question: a.question, options, kind }
}

function decodeLists(v: Obj): Decoded<ListsFrame> {
  const sessions = (x: unknown): (Obj & { id: string })[] | null =>
    Array.isArray(x) && x.every((s) => isObj(s) && isNonEmptyString(s.id)) ? (x as (Obj & { id: string })[]) : null
  const recentSessions = sessions(v.recentSessions)
  const archivedSessions = sessions(v.archivedSessions)
  const tabSessions = sessions(v.tabSessions)
  const statusSections = statusGroups(v.statusSections)
  const working = v.workingSessionIds ?? []
  const failed = v.failedSessionIds ?? []
  const needsYou = v.needsYouSessionIds ?? []
  if (!Array.isArray(v.tabs) || !recentSessions || !archivedSessions || !tabSessions) return fail('lists')
  if (statusSections === null) return fail('lists status sections')
  if (!isStrings(working)) return fail('lists working')
  if (!isStrings(failed)) return fail('lists failed')
  if (!isStrings(needsYou)) return fail('lists needs you')
  return ok({
    type: 'lists', tabs: v.tabs, recentSessions, archivedSessions, tabSessions, statusSections,
    workingSessionIds: working, failedSessionIds: failed, needsYouSessionIds: needsYou,
  })
}

/**
 * The status sections of a `lists` frame. Absent means `[]` (an older server).
 * Present but damaged is `null`, so the frame is dropped: a rail that groups
 * from these would otherwise render empty while the sessions were still there.
 */
function statusGroups(v: unknown): StatusSectionFrame[] | null {
  if (v === undefined) return []
  if (!Array.isArray(v)) return null
  const out: StatusSectionFrame[] = []
  for (const g of v) {
    if (!isObj(g) || !isNonEmptyString(g.status)) return null
    if (!Array.isArray(g.sessions) || !g.sessions.every((s) => isObj(s) && isNonEmptyString(s.id))) return null
    out.push({ status: g.status, sessions: g.sessions as (Obj & { id: string })[] })
  }
  return out
}

function isStrings(v: unknown): v is string[] {
  return Array.isArray(v) && v.every((x) => typeof x === 'string')
}

function isCount(v: unknown): v is number {
  return typeof v === 'number' && Number.isInteger(v) && v >= 0
}
