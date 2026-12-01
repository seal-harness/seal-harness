/**
 * The rows a session page lists: the messages (who wrote each one, when,
 * and its text), and the questions answered and approvals decided. Built on the transcript renderer;
 * a row object stays the same while what it shows is unchanged, so React
 * redraws only what changed.
 */

import { attachmentUrl } from '../api/attachments'
import type { WireEntry } from '../wire/entry'
import { answerRow, approvalOf, type DecisionRow } from './decisions'
import { rendererFor, type Message } from './rows'
import { callsOf, resultsOf, type Call, type Result } from './tools'

export type { DecisionRow } from './decisions'

/** A file attached to a message, with where to show it from and where to save it from. */
export type RowAttachment = {
  key: string
  kind: 'image' | 'file'
  name: string
  mediaType: string
  size: number | null
  view: string
  download: string
}

/** The fixed sentence for a turn that failed because of what the message carried. */
export const IMAGES_NOT_SUPPORTED = 'This model does not accept images.'

export type MessageRow = {
  kind: 'message'
  /** Stable while the message is the same message. */
  key: string
  /** The entry it was made from; null for the reply being written. */
  entry: string | null
  from: 'you' | 'agent' | 'seal'
  /** Who wrote it; null on a reply from the session's agent. */
  sender: string | null
  /** ISO time; empty when unknown. */
  at: string
  model: string | null
  tokens: number | null
  /** Markdown. */
  text: string
  /** Files the person attached; left out when there are none. */
  attachments?: RowAttachment[]
  streaming: boolean
}

/** Any row of the transcript. */
export type TranscriptRow = MessageRow | DecisionRow

/** What one entry adds, in order: rows, tool uses and tool results. */
type Piece = { row: MessageRow | DecisionRow } | { call: Call } | { result: Result }

// What an entry adds depends only on the entry, and entries never change
// once stored, so it is kept per entry object.
const piecesOf = new WeakMap<WireEntry, Piece[]>()

/** The failure's cause word, straight from the entry. */
function failureCause(e: WireEntry): string | null {
  const f = typeof e.payload === 'object' ? (e.payload.failure as { cause?: unknown } | undefined) : undefined
  return typeof f?.cause === 'string' ? f.cause : null
}

function textOf(m: Message, e: WireEntry): string {
  if (m.kind === 'turn-failure' && failureCause(e) === 'images-not-supported') return `\u26a0 Turn failed. ${IMAGES_NOT_SUPPORTED}`
  return m.blocks.flatMap((b) => (b.text ? [b.text] : [])).join('\n\n')
}

function attachmentsOf(m: Message, sessionId: string): RowAttachment[] {
  return m.blocks.flatMap((b) => {
    const a = b.attachment
    if (!a) return []
    return [{
      key: b.id ?? a.attachmentId, kind: a.kind, name: a.name, mediaType: a.mediaType, size: a.size,
      view: attachmentUrl(sessionId, a.attachmentId), download: attachmentUrl(sessionId, a.attachmentId, true),
    }]
  })
}

function usageOf(e: WireEntry): number | null {
  const p = e.payload
  if (typeof p !== 'object') return null
  const u = p.usage as { input_tokens?: unknown; output_tokens?: unknown } | undefined
  if (typeof u !== 'object' || u === null) return null
  const n = (v: unknown) => (typeof v === 'number' && Number.isFinite(v) ? v : 0)
  return n(u.input_tokens) + n(u.output_tokens)
}

function toRow(m: Message, e: WireEntry, sessionId: string): MessageRow | null {
  const text = textOf(m, e)
  const at = e.timestamp
  if (m.id === `${e.id}-user`) {
    const attachments = attachmentsOf(m, sessionId)
    if (!text && attachments.length === 0) return null
    const sender = e.channel === null || e.channel === 'web' ? 'You' : m.agentName
    return { kind: 'message', key: m.id, entry: e.id, from: 'you', sender, at, model: null, tokens: null, text, streaming: false, ...(attachments.length ? { attachments } : {}) }
  }
  if (!text) return null
  if (m.id === e.id || m.id === `${e.id}-asst`) {
    return { kind: 'message', key: m.id, entry: e.id, from: 'agent', sender: e.harness, at, model: e.model, tokens: usageOf(e), text, streaming: false }
  }
  return { kind: 'message', key: m.id, entry: e.id, from: 'seal', sender: m.agentName, at, model: null, tokens: null, text, streaming: false }
}

function piecesFor(e: WireEntry, messages: readonly Message[], sessionId: string): Piece[] {
  const approval = approvalOf(e)
  if (approval) return [{ row: approval }]
  const rows = messages.flatMap((m) => toRow(m, e, sessionId) ?? []).map((row) => ({ row }))
  // A request's tool results come before its text; a response's tool uses after its text.
  if (e.direction === 'request') return [...resultsOf(e).map((result) => ({ result })), ...rows]
  return [...rows, ...callsOf(e).map((call) => ({ call }))]
}

// Rows made from tool uses are kept by what they were made from, so an
// unchanged row stays the same object.
const answerCache = new WeakMap<Result, { call: Call | undefined; row: DecisionRow }>()

function cachedAnswer(call: Call | undefined, result: Result): DecisionRow {
  const had = answerCache.get(result)
  if (had && had.call === call) return had.row
  const row = answerRow(call, result, call ? `${call.entry}-ask-${call.id}` : `${result.entry}-ask-${result.id}`)
  answerCache.set(result, { call, row })
  return row
}

const ASK = 'ASK_HUMAN'

/** The rows for a session's entries, oldest first. */
export function messageRows(sessionId: string, entries: readonly WireEntry[]): TranscriptRow[] {
  if (entries.some((e) => !piecesOf.has(e))) {
    const renderer = rendererFor(sessionId)
    renderer.update([...entries], sessionId)
    for (const e of entries) {
      if (!piecesOf.has(e)) piecesOf.set(e, piecesFor(e, renderer.messagesFor(e.id), sessionId))
    }
  }
  // Each result belongs to the newest tool use before it with its id (ids repeat across responses).
  const latest = new Map<string, Call>()
  const resultOf = new Map<Call, Result>()
  const callOf = new Map<Result, Call>()
  for (const e of entries) {
    for (const p of piecesOf.get(e) ?? []) {
      if ('call' in p) latest.set(p.call.id, p.call)
      else if ('result' in p) {
        const call = latest.get(p.result.id)
        if (call && !resultOf.has(call)) {
          resultOf.set(call, p.result)
          callOf.set(p.result, call)
        }
      }
    }
  }
  const rows: TranscriptRow[] = []
  for (const e of entries) {
    for (const p of piecesOf.get(e) ?? []) {
      if ('row' in p) rows.push(p.row)
      else if ('result' in p) {
        const call = callOf.get(p.result)
        if (call?.name === ASK) rows.push(cachedAnswer(call, p.result))
      }
    }
  }
  return rows
}

/** "30 tokens", "18.4k tokens". */
export function tokensText(n: number): string {
  if (n < 1000) return `${n} tokens`
  const k = Math.round(n / 100) / 10
  return `${Number.isInteger(k) ? k.toFixed(0) : k.toFixed(1)}k tokens`
}

/** The local time of day, "14:02"; empty when the time is unknown. */
export function clockTime(iso: string): string {
  const d = new Date(iso)
  if (!iso || Number.isNaN(d.getTime())) return ''
  const pad = (n: number) => String(n).padStart(2, '0')
  return `${pad(d.getHours())}:${pad(d.getMinutes())}`
}
