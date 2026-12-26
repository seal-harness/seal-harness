/**
 * The rows a session page lists: the messages (who wrote each one, when,
 * and its text), the questions answered and approvals decided, and the
 * tools used between messages, as steps. Built on the transcript renderer;
 * a row object stays the same while what it shows is unchanged, so React
 * redraws only what changed.
 */

import { compactCount } from '../sessions/model'
import { attachmentUrl } from '../api/attachments'
import type { MachineFate, WireEntry } from '../wire/entry'
import { answerRow, approvalOf, type DecisionRow } from './decisions'
import { rendererFor, type Message } from './rows'
import { forkPoint, stepOf, stepsRow, type Step, type StepsRow } from './steps'
import { callsOf, oneLine, resultsOf, type Call, type Result } from './tools'
import { senderLabel, type MessageOrigin } from './origin'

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
  /**
   * Who wrote it. `'session'` is another session of Seal's own — a message an
   * agent sent with SESSION_SEND. It is deliberately not `'you'` with a badge:
   * right alignment and the `You` label are the operator's own signature, so a
   * second thing wearing them makes the transcript lie about who spoke. It
   * opens a turn like your own message does, because the send started one.
   */
  from: 'you' | 'session' | 'agent' | 'seal'
  /** Who wrote it; null on a reply from the session's agent. */
  sender: string | null
  /**
   * The session that sent a `from: 'session'` message: its id, and what the
   * reader can recognise it by. The id is never the heading — it is the least
   * useful thing to lead with and nobody reads it — but it is what you act on,
   * so it stays available to copy. `title` is the session's name when a person
   * or an agent gave it one; `agent` is the agent that sent it, only when that
   * name was chosen rather than derived.
   */
  origin?: {
    id: string
    title: string | null
    agent: string | null
  }
  /**
   * The sender is the generic "You" that stands for the reader themselves, rather than a name.
   * A person on a chat channel may genuinely be called "You", so the decision "this row is the
   * reader's own" is carried as a fact from where the channel is known, never inferred later
   * by comparing the display name to a string.
   */
  genericSender?: boolean
  /** ISO time; empty when unknown. */
  at: string
  model: string | null
  tokens: number | null
  /** The reply's tokens in and out, when the reply said; left out otherwise. */
  split?: { in: number; out: number }
  /** Markdown. */
  text: string
  /** What the model thought before it replied, one text per block; left out when there is none. */
  thinking?: string[]
  /** Files the person attached; left out when there are none. */
  attachments?: RowAttachment[]
  /** The reply was stopped before it was finished; left out otherwise. */
  stopped?: true
  /** The row says a turn failed; left out otherwise. */
  failed?: true
  /** A short note from Seal (e.g. the model was changed), shown small; left out otherwise. */
  note?: true
  /**
   * How many conversation lines a fork made at this message copies: up to
   * and including it. Left out where a fork can't start (a note from Seal,
   * the reply being written, an entry that does not say).
   */
  forkAt?: number
  /**
   * A day's first row wears the date it belongs to, so a change of day is marked
   * wherever it falls — including inside one turn that crossed midnight. Stamped
   * after grouping, from the previous emitted row's date.
   */
  dayChange?: string
  /**
   * What a Seal row is where the kind alone cannot say: setting up the session's
   * repository is its own row and is never folded away. Set from the branch the
   * row was built in, never echoed from transcript data.
   */
  purpose?: 'repo'
  streaming: boolean
}

/**
 * What the session's model was sent before the first message: the system
 * prompt, or the tools it could use. Shown closed, with a one-line summary.
 */
export type PreambleRow = {
  kind: 'preamble'
  key: string
  entry: string
  at: string
  streaming: false
  /** "System prompt" or "Tools". */
  title: string
  /** One line: the prompt's first line, or "3 tools: a, b, c". */
  summary: string
  /** All of it: the prompt, or the tools as sent, as JSON. */
  body: string
  /** The body is code (JSON) rather than prose. */
  mono: boolean
  /** On a loaded skill: how many conversation lines a fork made here copies. */
  forkAt?: number
  /**
   * What this preamble is, where the kind alone cannot say: a loaded skill is a
   * preamble too, but unlike the system prompt and the tools it is never folded
   * away. Set where the row is built, from the branch it came from — never echoed
   * from transcript data.
   */
  what?: 'system' | 'tools' | 'skill' | 'compaction'
}

/**
 * The one line standing in for a turn's work at the first position: how long,
 * how many steps, and what ran. It is the turn's own control, so it carries a
 * stable key and a time, and is never streaming.
 */
export type TurnWorkRow = {
  kind: 'turnwork'
  key: string
  /** Synthesized from rows, not from an entry: null, like the reply being written. */
  entry: null
  /** The turn this line stands for. */
  turnId: string
  /** When the turn's first row happened; empty when unknown. */
  at: string
  streaming: false
  /** The whole summary: `seal-coder worked 44 s · 6 steps · read 2 files, ran make check`. */
  text: string
}

/** Any row of the transcript. */
export type TranscriptRow = MessageRow | DecisionRow | StepsRow | PreambleRow | TurnWorkRow

/** What one entry adds, in order: rows, tool uses and tool results. */
type Piece = { row: MessageRow | DecisionRow | PreambleRow } | { call: Call } | { result: Result }

// What an entry adds is kept per entry object, with the messages it was made
// from and the origin it resolved to: they change only when the entry, its
// place, or the sending session's name does (the first request carries the
// system prompt and tools rows; a session row's label comes from the lists,
// which may arrive after the entries).
type Pieces = { from: readonly Message[]; origin: MessageOrigin | undefined; pieces: Piece[] }
const piecesOf = new WeakMap<WireEntry, Pieces>()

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

/** "1 tool: a", "3 tools: a, b, c". */
function toolsSummary(names: readonly string[]): string {
  return `${names.length} ${names.length === 1 ? 'tool' : 'tools'}: ${names.join(', ')}`
}

function preambleRow(m: Message, e: WireEntry): PreambleRow | null {
  const base = { kind: 'preamble' as const, key: m.id, entry: e.id, at: e.timestamp, streaming: false as const }
  if (m.compaction) {
    const first = m.compaction.summary.split('\n').find((l) => l.trim()) ?? ''
    return {
      ...base,
      title: `Conversation checkpoint \u2014 ${m.compaction.folded} messages summarized`,
      summary: oneLine(first),
      body: m.compaction.summary,
      mono: false,
      what: 'compaction',
    }
  }
  for (const b of m.blocks) {
    if (b.collapsedText !== undefined) {
      const first = b.collapsedText.split('\n').find((l) => l.trim()) ?? ''
      return { ...base, title: 'System prompt', summary: oneLine(first), body: b.collapsedText, mono: false, what: 'system' }
    }
    if (b.toolDefs) return { ...base, title: 'Tools', summary: toolsSummary(b.toolDefs.names), body: b.toolDefs.json, mono: true, what: 'tools' }
  }
  return null
}

/** A loaded skill: "Skill demo-skill", its description, and its text. */
function skillRow(m: Message, e: WireEntry, call: { input: unknown; result?: string }): PreambleRow {
  const p = typeof e.payload === 'object' ? e.payload : {}
  const result = (p.result ?? {}) as { id?: unknown; description?: unknown }
  const inputId = (call.input as { id?: unknown } | null)?.id
  const id = typeof result.id === 'string' && result.id ? result.id : typeof inputId === 'string' ? inputId : ''
  const body = call.result ?? ''
  const description = typeof result.description === 'string' ? result.description.trim() : ''
  const summary = description || oneLine(body.split('\n').find((l) => l.trim()) ?? '')
  return { kind: 'preamble', key: m.id, entry: e.id, at: e.timestamp, streaming: false, title: id ? `Skill ${id}` : 'Skill', summary, body, mono: false, what: 'skill', ...forkOf(e) }
}

/** Where a fork at an entry starts: after it, when the entry says. */
const forkOf = (e: WireEntry): { forkAt?: number } => (e.convLen !== null ? { forkAt: e.convLen } : {})

function toRow(m: Message, e: WireEntry, sessionId: string, origin: MessageOrigin | undefined): MessageRow | PreambleRow | null {
  if (m.compaction || m.id === `${e.id}-sys` || m.id === `${e.id}-tools`) return preambleRow(m, e)
  const text = textOf(m, e)
  const at = e.timestamp
  if (m.id === `${e.id}-user`) {
    const attachments = attachmentsOf(m, sessionId)
    if (!text && attachments.length === 0) return null
    // A message another session sent with SESSION_SEND is not the operator's.
    // Its heading is the sender's name or agent, never its id; the id rides on
    // the row as something to copy (`origin`). It is emphatically not generic:
    // the sender is a specific session, even when all that is known is its id.
    if (e.channel === 'agent') {
      const sender = senderLabel(origin)
      return { kind: 'message', key: m.id, entry: e.id, from: 'session', sender, at, model: null, tokens: null, text, streaming: false, ...(origin ? { origin } : {}), ...(attachments.length ? { attachments } : {}), ...forkOf(e) }
    }
    // The generic name is ours, minted here for a message with no channel identity; a name from
    // a channel is a person's, even if that person is called "You".
    const generic = e.channel === null || e.channel === 'web'
    const sender = generic ? 'You' : m.agentName
    return { kind: 'message', key: m.id, entry: e.id, from: 'you', sender, at, model: null, tokens: null, text, streaming: false, ...(generic ? { genericSender: true as const } : {}), ...(attachments.length ? { attachments } : {}), ...forkOf(e) }
  }
  // A loaded skill is its own row: its name, and the skill itself in a part that opens.
  const skill = m.id === `${e.id}-skillload` ? m.blocks.find((b) => b.toolCall)?.toolCall : undefined
  if (skill) return skillRow(m, e, skill)
  // A note about a command (a model change, a stop) is small and not a reply: no fork starts there.
  if (m.kind === 'note') return { kind: 'message', key: m.id, entry: e.id, from: 'seal', sender: 'Seal', at, model: null, tokens: null, text, note: true, streaming: false }
  // A repository set up from the new-session page (or by Seal) is its own row, before the first message.
  const repo = m.id === `${e.id}-setuprepo` ? m.blocks.find((b) => b.toolCall)?.toolCall : undefined
  if (repo) return { kind: 'message', key: m.id, entry: e.id, from: 'seal', sender: m.agentName, at, model: null, tokens: null, text: repoText(repo), purpose: 'repo' as const, streaming: false, ...forkOf(e) }
  const thinking = m.blocks.flatMap((b) => (b.thinkingText ? [b.thinkingText] : []))
  if (!text && thinking.length === 0) return null
  if (m.id === e.id || m.id === `${e.id}-asst`) {
    const stopped = e.direction === 'response' && e.outcome === 'stopped'
    const split = splitOf(e)
    return {
      kind: 'message', key: m.id, entry: e.id, from: 'agent', sender: e.harness, at, model: e.model, tokens: split && split.in + split.out, text, streaming: false,
      ...(thinking.length ? { thinking } : {}), ...(split ? { split } : {}), ...(stopped ? { stopped: true as const } : {}), ...forkOf(e),
    }
  }
  const failed = m.kind === 'turn-failure'
  return { kind: 'message', key: m.id, entry: e.id, from: 'seal', sender: m.agentName, at, model: null, tokens: null, text, streaming: false, ...(failed ? { failed: true as const, ...forkOf(e) } : {}) }
}

function piecesFor(e: WireEntry, messages: readonly Message[], sessionId: string, origin: MessageOrigin | undefined): Piece[] {
  const approval = approvalOf(e)
  if (approval) return [{ row: approval }]
  const rows = messages.flatMap((m) => toRow(m, e, sessionId, origin) ?? []).map((row) => ({ row }))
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
const SHOW = 'SHOW_HUMAN'
const shownCache = new WeakMap<Call, { result: Result | undefined; row: MessageRow | null }>()

/** What the agent showed the person, as one of its messages; null when the call carries no message. */
function shownRow(call: Call, result: Result | undefined): MessageRow | null {
  const had = shownCache.get(call)
  if (had && had.result === result) return had.row
  const text = (call.input as { message?: unknown } | null)?.message
  const row: MessageRow | null = typeof text === 'string' && text.trim()
    ? { kind: 'message', key: `${call.entry}-show-${call.id}`, entry: call.entry, from: 'agent', sender: null, at: call.at, model: null, tokens: null, text, streaming: false, ...forkPoint(call, result) }
    : null
  shownCache.set(call, { result, row })
  return row
}

/**
 * Split consecutive calls into runs that share one machine fate, keeping
 * call order. A `null` fate is NOT a machine: a machine-less run never joins
 * a machine run beside it, and a failed `alpha` never joins one that really
 * ran on `alpha` (their headings say different things).
 */
/** Whether two machine fates say the same thing. A null fate is not a machine. */
const sameFate = (a: MachineFate | null, b: MachineFate | null): boolean =>
  a === b || (a !== null && b !== null && a.name === b.name && a.ran === b.ran)

function machineRuns(calls: readonly Call[], fateOf: (c: Call) => MachineFate | null): Call[][] {
  const runs: Call[][] = []
  let run: Call[] = []
  let fate: MachineFate | null = null
  for (const call of calls) {
    const f = fateOf(call)
    if (run.length > 0 && !sameFate(fate, f)) {
      runs.push(run)
      run = []
    }
    fate = f
    run.push(call)
  }
  if (run.length > 0) runs.push(run)
  return runs
}

/**
 * The rows for a session's entries, oldest first. `view` names the renderer
 * when the entries are another view of the session, e.g. a fork's copy, so
 * the session's own view is left as it is.
 *
 * A row for a message another session sent carries that session's **id** and
 * nothing else: its name and agent live in the session lists, which arrive on
 * their own schedule and can be renamed at any time. Resolving the name here
 * would bake in whatever the lists said when the transcript happened to load
 * — see `originOf`, which the row resolves through at render time instead.
 */
export function messageRows(
  sessionId: string,
  entries: readonly WireEntry[],
  view = sessionId,
): TranscriptRow[] {
  const originOfEntry = (e: WireEntry): MessageOrigin | undefined =>
    e.channel === 'agent' && e.userId !== null ? { id: e.userId, title: null, agent: null } : undefined
  if (entries.some((e) => !piecesOf.has(e))) {
    const renderer = rendererFor(view)
    renderer.update([...entries], sessionId)
    for (const e of entries) {
      const from = renderer.messagesFor(e.id)
      const origin = originOfEntry(e)
      const had = piecesOf.get(e)
      // Compared by value: a fresh origin object is made on every call, so a
      // reference test would rebuild every session row on every tick.
      if (had?.from !== from || had.origin?.id !== origin?.id) {
        piecesOf.set(e, { from, origin, pieces: piecesFor(e, from, sessionId, origin) })
      }
    }
  }
  // Each result belongs to the newest tool use before it with its id (ids repeat across responses).
  const latest = new Map<string, Call>()
  const resultOf = new Map<Call, Result>()
  const callOf = new Map<Result, Call>()
  // Each call remembers the machine it ran on. Written onto the Call OBJECT
  // (not into a Map keyed by id: ids repeat across responses, so a string key
  // would collide). Done in this pass, so `latest` holds only the calls that
  // came BEFORE the entry naming them.
  for (const e of entries) {
    for (const [id, fate] of Object.entries(e.machines ?? {})) {
      const call = latest.get(id)
      if (call) call.machine = fate
    }
    for (const p of piecesOf.get(e)?.pieces ?? []) {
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
  // The machine a call ran on, or null when an earlier entry named none.
  const fateOf = (c: Call): MachineFate | null => c.machine ?? null
  const flush = () => {
    if (group.length === 0) return
    // Split into consecutive runs by machine BEFORE building rows, so the
    // machine name is stated once per block and call order is untouched.
    for (const run of machineRuns(group, fateOf)) {
      const results = run.map((c) => resultOf.get(c))
      const steps = run.map((c, i) => cachedStep(c, results[i]))
      const machine = fateOf(run[0]!)
      const newest = [...run.map((c) => c.entry), ...results.flatMap((r) => (r ? [r.entry] : []))]
        .reduce((a, b) => ((order.get(b) ?? -1) > (order.get(a) ?? -1) ? b : a))
      const had = stepsCache.get(run[0]!)
      const same = had && had.entry === newest && sameFate(had.machine, machine)
        && had.steps.length === steps.length && had.steps.every((s, i) => s === steps[i])
      const row = same ? had : stepsRow(sessionId, run, steps, results, newest, machine)
      stepsCache.set(run[0]!, row)
      rows.push(row)
    }
    group = []
  }
  for (const e of entries) {
    for (const p of piecesOf.get(e)?.pieces ?? []) {
      if ('row' in p) {
        flush()
        rows.push(p.row)
      } else if ('call' in p) {
        const shown = p.call.name === SHOW ? shownRow(p.call, resultOf.get(p.call)) : null
        if (shown) {
          flush()
          rows.push(shown)
        } else if (p.call.name !== ASK) group.push(p.call)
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
  return `${compactCount(n)} tokens`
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

/**
 * When a message was written: the time of day for today, "14:02"; the date
 * too for an earlier day, "2026-11-30 14:02"; empty when unknown.
 */
export function messageTime(iso: string, now: Date = new Date()): string {
  const time = clockTime(iso)
  if (!time) return ''
  const d = new Date(iso)
  if (d.getFullYear() === now.getFullYear() && d.getMonth() === now.getMonth() && d.getDate() === now.getDate()) return time
  const pad = (n: number) => String(n).padStart(2, '0')
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${time}`
}
