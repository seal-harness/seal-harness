/**
 * The rows a session page lists: the messages (who wrote each one, when,
 * and its text), the questions answered and approvals decided, and the
 * tools used between messages, as steps. Built on the transcript renderer;
 * a row object stays the same while what it shows is unchanged, so React
 * redraws only what changed.
 */

import { attachmentUrl } from '../api/attachments'
import type { WireEntry } from '../wire/entry'
import { answerRow, approvalOf, type DecisionRow } from './decisions'
import { rendererFor, type Message } from './rows'
import { stepOf, stepsRow, type Step, type StepsRow } from './steps'
import { callsOf, resultsOf, type Call, type Result } from './tools'

export type { DecisionRow } from './decisions'
export type { Step, StepsRow } from './steps'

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
  /** The reply's tokens in and out, when the reply said; left out otherwise. */
  split?: { in: number; out: number }
  /** Markdown. */
  text: string
  /** Files the person attached; left out when there are none. */
  attachments?: RowAttachment[]
  /** The reply was stopped before it was finished; left out otherwise. */
  stopped?: true
  /** The row says a turn failed; left out otherwise. */
  failed?: true
  /**
   * How many conversation lines a fork made at this message copies. Set on a
   * reply that ends its turn (no tool uses waiting for results); left out
   * where a fork can't start.
   */
  forkAt?: number
  streaming: boolean
}

/** Any row of the transcript. */
export type TranscriptRow = MessageRow | DecisionRow | StepsRow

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

function splitOf(e: WireEntry): { in: number; out: number } | null {
  const p = e.payload
  if (typeof p !== 'object') return null
  const u = p.usage as { input_tokens?: unknown; output_tokens?: unknown } | undefined
  if (typeof u !== 'object' || u === null) return null
  const n = (v: unknown) => (typeof v === 'number' && Number.isFinite(v) ? v : 0)
  return { in: n(u.input_tokens), out: n(u.output_tokens) }
}

/** What setting up the session's repository did: e.g. "Cloned into repo", and from where. */
function repoText(call: { input: unknown; result?: string }): string {
  const url = (call.input as { url?: unknown } | null)?.url
  const from = typeof url === 'string' && url.trim() ? ` from \`${url.trim()}\`` : ''
  return `${call.result || 'Repository set up'}${from}`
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
  // A repository set up from the new-session page (or by Seal) is its own row, before the first message.
  const repo = m.id === `${e.id}-setuprepo` ? m.blocks.find((b) => b.toolCall)?.toolCall : undefined
  if (repo) return { kind: 'message', key: m.id, entry: e.id, from: 'seal', sender: m.agentName, at, model: null, tokens: null, text: repoText(repo), streaming: false }
  if (!text) return null
  if (m.id === e.id || m.id === `${e.id}-asst`) {
    const stopped = e.direction === 'response' && e.outcome === 'stopped'
    const forkAt = e.direction === 'response' && e.convLen !== null && callsOf(e).length === 0 ? e.convLen : null
    const split = splitOf(e)
    return {
      kind: 'message', key: m.id, entry: e.id, from: 'agent', sender: e.harness, at, model: e.model, tokens: split && split.in + split.out, text, streaming: false,
      ...(split ? { split } : {}), ...(stopped ? { stopped: true as const } : {}), ...(forkAt !== null ? { forkAt } : {}),
    }
  }
  const failed = m.kind === 'turn-failure'
  return { kind: 'message', key: m.id, entry: e.id, from: 'seal', sender: m.agentName, at, model: null, tokens: null, text, streaming: false, ...(failed ? { failed: true as const } : {}) }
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
const stepCache = new WeakMap<Call, { result: Result | undefined; step: Step }>()
const stepsCache = new WeakMap<Call, StepsRow>()
const answerCache = new WeakMap<Result, { call: Call | undefined; row: DecisionRow }>()

function cachedStep(call: Call, result: Result | undefined): Step {
  const had = stepCache.get(call)
  if (had && had.result === result) return had.step
  const step = stepOf(call, result)
  stepCache.set(call, { result, step })
  return step
}

function cachedAnswer(call: Call | undefined, result: Result): DecisionRow {
  const had = answerCache.get(result)
  if (had && had.call === call) return had.row
  const row = answerRow(call, result, call ? `${call.entry}-ask-${call.id}` : `${result.entry}-ask-${result.id}`)
  answerCache.set(result, { call, row })
  return row
}

const ASK = 'ASK_HUMAN'

/**
 * The rows for a session's entries, oldest first. `view` names the renderer
 * when the entries are another view of the session, e.g. a fork's copy, so
 * the session's own view is left as it is.
 */
export function messageRows(sessionId: string, entries: readonly WireEntry[], view = sessionId): TranscriptRow[] {
  if (entries.some((e) => !piecesOf.has(e))) {
    const renderer = rendererFor(view)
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
  const order = new Map(entries.map((e, i) => [e.id, i]))
  const rows: TranscriptRow[] = []
  let group: Call[] = []
  const flush = () => {
    if (group.length === 0) return
    const results = group.map((c) => resultOf.get(c))
    const steps = group.map((c, i) => cachedStep(c, results[i]))
    const newest = [...group.map((c) => c.entry), ...results.flatMap((r) => (r ? [r.entry] : []))]
      .reduce((a, b) => ((order.get(b) ?? -1) > (order.get(a) ?? -1) ? b : a))
    const had = stepsCache.get(group[0]!)
    const same = had && had.entry === newest && had.steps.length === steps.length && had.steps.every((s, i) => s === steps[i])
    const row = same ? had : stepsRow(sessionId, group, steps, results, newest)
    stepsCache.set(group[0]!, row)
    rows.push(row)
    group = []
  }
  for (const e of entries) {
    for (const p of piecesOf.get(e) ?? []) {
      if ('row' in p) {
        flush()
        rows.push(p.row)
      } else if ('call' in p) {
        if (p.call.name !== ASK) group.push(p.call)
      } else {
        const call = callOf.get(p.result)
        if (call?.name === ASK) {
          flush()
          rows.push(cachedAnswer(call, p.result))
        }
      }
    }
  }
  flush()
  return rows
}

/** "30 tokens", "18.4k tokens". */
export function tokensText(n: number): string {
  if (n < 1000) return `${n} tokens`
  const k = Math.round(n / 100) / 10
  return `${Number.isInteger(k) ? k.toFixed(0) : k.toFixed(1)}k tokens`
}

/** "18.4k tokens (18k in, 400 out)": the total, and how it splits when known. */
export function tokensSplitText(total: number, split?: { in: number; out: number }): string {
  if (!split) return tokensText(total)
  const short = (n: number) => tokensText(n).replace(/ tokens$/, '')
  return `${tokensText(total)} (${short(split.in)} in, ${short(split.out)} out)`
}

/** The local time of day, "14:02"; empty when the time is unknown. */
export function clockTime(iso: string): string {
  const d = new Date(iso)
  if (!iso || Number.isNaN(d.getTime())) return ''
  const pad = (n: number) => String(n).padStart(2, '0')
  return `${pad(d.getHours())}:${pad(d.getMinutes())}`
}
