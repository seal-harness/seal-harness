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
  thinkingSessionIds: string[]
}

export type Frame =
  | { type: 'hello'; serverStartedAt: string }
  | { type: 'heartbeat' }
  | ListsFrame
  | { type: 'activity'; sessionId: string; activity: Activity }
  | { type: 'entry'; sessionId: string; entry: WireEntry }
  /** The live reply so far. `turnText` is every reply of the turn, when sent. */
  | { type: 'entry-update'; sessionId: string; entry: WireEntry; turnText: string | null }
  | { type: 'ask'; sessionId: string; ask: Ask }
  | { type: 'ask_resolved'; sessionId: string; askId: string; resolution: string }
  | { type: 'replay-end'; sessionId: string; lastReplayedEntryId: string | null }
  | {
      type: 'entries-chunk'
      sessionId: string
      entries: WireEntry[]
      hasMore: boolean | null
      totalCount: number | null
      requestBefore: string | null
    }
  | { type: 'changed'; what: 'agent-defs' | 'skills' | 'repos' }
  | { type: 'overflow' }
  | { type: 'error'; code: string | null; message: string }

/** The focus message: stream this session's entries, replaying after `since`. */
export function focusMessage(sessionId: string, since?: string): string {
  return JSON.stringify(since === undefined ? { op: 'focus', sessionId } : { op: 'focus', sessionId, since })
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
    case 'hello':
      return typeof v.serverStartedAt === 'string' ? ok({ type, serverStartedAt: v.serverStartedAt }) : fail('hello')
    case 'heartbeat':
    case 'overflow':
      return ok({ type })
    case 'agent-defs-changed':
      return ok({ type: 'changed', what: 'agent-defs' })
    case 'skills-changed':
      return ok({ type: 'changed', what: 'skills' })
    case 'repos-changed':
      return ok({ type: 'changed', what: 'repos' })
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
  switch (type) {
    case 'activity': {
      const activity = decodeActivity(v.activity)
      return activity === null ? fail('activity') : ok({ type, sessionId, activity })
    }
    case 'entry': {
      const e = decodeEntry(v.entry)
      return e.ok ? ok({ type, sessionId, entry: e.value }) : e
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
      return last === undefined ? fail('replay-end') : ok({ type, sessionId, lastReplayedEntryId: last })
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
  const thinking = v.thinkingSessionIds ?? []
  if (!Array.isArray(v.tabs) || !recentSessions || !archivedSessions || !tabSessions) return fail('lists')
  if (!Array.isArray(thinking) || !thinking.every((t) => typeof t === 'string')) return fail('lists thinking')
  return ok({ type: 'lists', tabs: v.tabs, recentSessions, archivedSessions, tabSessions, thinkingSessionIds: thinking })
}
