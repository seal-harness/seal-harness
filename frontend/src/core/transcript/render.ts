/**
 * What the page shows, given the turns and one committed fold bundle.
 *
 * A row is EMITTED at a position or it is not: a turn shown as a conversation
 * emits only its own control and the rows at `minLevel` 1, so everything behind
 * it is off the page rather than merely collapsed. An emitted item is then OPEN
 * or closed. Both questions are answered from the bundle and nothing else, so
 * the range re-anchored before a change and the render after it always agree.
 *
 * Monotonicity is arithmetic, not a table: a turn's floor never lowers as the
 * level rises (`turnFloor`), and an item is open exactly when its own `minLevel`
 * is at or below that floor (`resolveOpen`). So `visible@n ⇒ visible@(n+1)`.
 */

import { countClause, turnWorkParts } from './labels'
import type { MessageRow, TranscriptRow, TurnWorkRow } from './messages'
import { liveOverrides, resolveOpen, turnFloor, type FoldBundle, type Overrides } from './overrides'
import { durationText } from './steps'
import type { Turn } from './turns'

/** How one emitted row is shown; `open` is the row's own disclosure state. */
export type RenderedRow = {
  row: TranscriptRow
  /** The row's disclosure is open. Meaningless for rows with nothing to disclose. */
  open: boolean
  /** Per thinking block: open or closed, in the order the blocks were written. */
  blocks?: { thinking: boolean[] }
  /** Per step of a steps row: whether its input and its result are shown. */
  steps?: { input: boolean; result: boolean }[]
  /** The date this row begins, when the day changed at it. */
  dayChange?: string
}

/** One item's id, as a person's choice is kept under it. */
export const rowId = (key: string) => `r:${key}`
export const turnItemId = (turnId: string) => `turn:${turnId}`
export const thinkingId = (rowKey: string, i: number) => `${rowKey}:think:${i}`
export const inputId = (stepKey: string) => `i:${stepKey}`
export const resultId = (stepKey: string) => `p:${stepKey}`

/** The lowest position at which each kind of row is open by default. */
const MIN_LEVEL = {
  /** Your message, a never-folded row, and the turn's own control. */
  always: 1,
  /** A reply, a steps row's list of steps, and a note inside a turn. */
  work: 2,
  /** Thinking, a step's input and result, and what the model was sent. */
  everything: 3,
} as const

/**
 * Rows that are always emitted, whatever the position: everything the reader is a
 * party to rather than detail they did not ask for. "Never folded" means always
 * emitted and never hidden — it does not mean "open", so a preamble's body being
 * closed at the first positions does not contradict it.
 */
function alwaysEmitted(r: TranscriptRow): boolean {
  if (r.kind === 'decision') return true
  if (r.kind === 'turnwork') return true
  if (r.kind === 'steps') return false
  // What the model was sent, and a loaded skill: emitted as their one-line summary at every
  // position, their body opening at the last one.
  if (r.kind === 'preamble') return true
  // A message row: Seal's notes, a turn's failure, a stopped reply, the repository setup.
  if (r.note === true || r.failed === true || r.stopped === true || r.purpose === 'repo') return true
  // A notice — a line Seal said in the session that is not part of its transcript (a host key
  // pinned, the context nearly full). It is Seal speaking, not this turn's work or its reply, and
  // it has no time and no entry to be folded against; at any position it is the whole of what it
  // says. Without this it is dropped below the last position, where nobody would ever read it.
  return isSealNotice(r)
}

/** A notice: Seal's own words, with no direction, time or entry to belong to a turn's work. */
function isSealNotice(r: TranscriptRow): boolean {
  return r.kind === 'message' && r.from === 'seal' && r.entry === null
}

/** A row emitted at a turn's conversation shape, when its work is folded away. */
function conversationRow(r: TranscriptRow, isFinal: boolean): boolean {
  if (alwaysEmitted(r)) return true
  if (r.kind !== 'message') return false
  // Your own message, and one another session sent: both are a party to the
  // conversation rather than detail of this turn's work, and a session's
  // message is what the turn was opened by.
  if (r.from === 'you' || r.from === 'session') return true
  // The turn's own reply stays in full: this is what makes position 1 read as a conversation.
  return isFinal
}

/** The summary line's whole text: `seal-coder worked 44 s · 6 steps · read 2 files, ran make check`. */
export function workLineText(turn: Turn): string {
  const parts = turnWorkParts(turn)
  const clauses: string[] = []
  if (parts.ms !== null) clauses.push(`worked ${durationText(parts.ms)}`)
  const count = countClause(parts)
  if (count) clauses.push(count)
  if (parts.what) clauses.push(parts.what)
  const did = clauses.length > 0 ? clauses.join(' · ') : 'did no work'
  return `${parts.sender} ${did}`
}

const workRow = (turn: Turn): TurnWorkRow => ({
  kind: 'turnwork',
  key: `${turn.id}-work`,
  entry: null,
  turnId: turn.id,
  at: turn.rows[0]!.at,
  streaming: false,
  text: workLineText(turn),
})

/** The turn's rows as a conversation: its control, your message, the never-folded rows and the reply. */
function conversation(rows: readonly TranscriptRow[], turn: Turn, work: TurnWorkRow | null): TranscriptRow[] {
  const out: TranscriptRow[] = []
  const finalKey = turn.final?.key
  for (const r of rows) {
    if (r.key === turn.header.key && work) {
      out.push(r)
      out.push(work)
      continue
    }
    if (conversationRow(r, r.key === finalKey)) out.push(r)
  }
  // The opening turn has no `you` row to hang the control on, so it goes at the front.
  if (work && rows[0]?.key !== turn.header.key && !out.includes(work)) out.unshift(work)
  return out
}

/** The turn's rows with its work shown: everything, at each row's own level. */
function expanded(rows: readonly TranscriptRow[], turn: Turn, work: TurnWorkRow | null): TranscriptRow[] {
  const out: TranscriptRow[] = []
  for (const r of rows) {
    out.push(r)
    if (r.key === turn.header.key && work) out.push(work)
  }
  if (work && !out.includes(work)) out.unshift(work)
  return out
}

/**
 * The rows to show, in order, from the turns and the one committed bundle.
 * `sessionId` scopes the memo so it cannot grow across every session a tab visits.
 */
export function renderRows(turns: readonly Turn[], bundle: FoldBundle, sessionId: string): RenderedRow[] {
  const memo = memoFor(sessionId)
  const overrides = liveOverrides(bundle.overrides, bundle.level)
  const pinned = new Set(bundle.pinned)
  const out: RenderedRow[] = []
  let lastDay: string | null = null
  for (const turn of turns) {
    // Only the turn being written is open: a live row belongs to the last turn,
    // and historical turns keep the position's shape while it streams.
    const running = bundle.running && turn.rows.some((r) => r.streaming)
    const key = foldKey(bundle, running)
    const cached = memo.get(turn.id)
    const hit = cached !== undefined && sameTurn(cached, turn, key)
    const shown = hit ? cached.rows : build(turn, bundle, running, overrides, pinned)
    if (!hit) memo.set(turn.id, { key, rows: shown, source: turn.rows })
    for (const r of shown) {
      const day = dayOf(r.row.at)
      const dayChange = day !== null && lastDay !== null && day !== lastDay ? day : undefined
      if (day !== null) lastDay = day
      out.push(dayChange === undefined ? r : { ...r, dayChange })
    }
  }
  return out
}

/** The date an ISO time falls on, or null when it does not parse (a Seal notice carries no time). */
function dayOf(iso: string): string | null {
  if (!iso) return null
  const d = new Date(iso)
  return Number.isNaN(d.getTime()) ? null : iso.slice(0, 10)
}

/** One turn, from the bundle: its control, and whether its work is shown. */
function build(turn: Turn, bundle: FoldBundle, running: boolean, overrides: Overrides, pinned: ReadonlySet<string>): RenderedRow[] {
  const floor = turnFloor(bundle.level, overrides, turn.id, running)
  const open = turn.hasWork ? turnWorkIsOpen(turn, overrides, pinned, floor) : false
  const work = turn.hasWork ? workRow(turn) : null
  const rows = open ? expanded(turn.rows, turn, work) : conversation(turn.rows, turn, work)
  return rows.map((row) => ({
    row,
    open: rowOpen(row, overrides, pinned, floor),
    ...(row.kind === 'message' && row.thinking
      ? { blocks: { thinking: row.thinking.map((_, i) => thinkingOpen(row, i, overrides, pinned, floor)) } }
      : {}),
    ...(row.kind === 'steps' ? { steps: row.steps.map((s) => stepShown(s.key, overrides, pinned, floor)) } : {}),
  }))
}

/** Whether a turn's work is shown: its own control, else whether the reader is inside the turn already. */
function turnWorkIsOpen(turn: Turn, overrides: Overrides, pinned: ReadonlySet<string>, floor: number): boolean {
  const id = turnItemId(turn.id)
  // Pinned: a row of this turn is in use, so the turn cannot fold away from under it.
  if (pinned.has(turn.header.key) || [...pinned].some((k) => turn.rows.some((r) => r.key === k))) return true
  if (overrides.has(id)) return overrides.get(id) === true
  // The anchor is deliberately NOT consulted: rev 2 passed it here as a forced open and nothing
  // ever released it, so a row stayed welded open after a later move to position 1. A link's
  // reveal enters as an override in the level-tagged map instead, and retires with it.
  return floor >= MIN_LEVEL.work
}

/** Whether an emitted row's own disclosure is open. */
function rowOpen(row: TranscriptRow, overrides: Overrides, pinned: ReadonlySet<string>, floor: number): boolean {
  const id = rowId(row.key)
  if (row.kind === 'preamble') {
    // A skill is never folded, but its body still opens at the last position.
    const minLevel = row.what === 'skill' ? MIN_LEVEL.everything : MIN_LEVEL.everything
    return resolveOpen({ id, minLevel, overrides, pinned: pinned.has(row.key), floor })
  }
  if (row.kind === 'steps') return resolveOpen({ id, minLevel: MIN_LEVEL.work, overrides, pinned: pinned.has(row.key), floor })
  if (row.kind === 'turnwork') return floor >= MIN_LEVEL.work
  return false
}

/** Whether one thinking block is open. Its id carries the row's key, so it cannot leak onto another row. */
function thinkingOpen(row: MessageRow, i: number, overrides: Overrides, pinned: ReadonlySet<string>, floor: number): boolean {
  const id = thinkingId(row.key, i)
  return resolveOpen({ id, minLevel: MIN_LEVEL.everything, overrides, pinned: pinned.has(id), floor })
}

/** Whether a step's input and result are shown. */
function stepShown(stepKey: string, overrides: Overrides, pinned: ReadonlySet<string>, floor: number): { input: boolean; result: boolean } {
  const input = resolveOpen({ id: inputId(stepKey), minLevel: MIN_LEVEL.everything, overrides, pinned: pinned.has(inputId(stepKey)), floor })
  const result = resolveOpen({ id: resultId(stepKey), minLevel: MIN_LEVEL.everything, overrides, pinned: pinned.has(resultId(stepKey)), floor })
  return { input, result }
}

/** Every row id the position shows, for the conservation and monotonicity properties. */
export function visibleRows(rows: readonly RenderedRow[]): string[] {
  return rows.map((r) => r.row.key)
}

// Per-turn render memo: `messageRows` returns a fresh array every tick, so a memo keyed on the
// Turn object would miss always. Rows are stable objects, so comparing them by reference works.
type Cached = { key: string; rows: RenderedRow[]; source: readonly TranscriptRow[] }
const memos = new Map<string, Map<string, Cached>>()

function memoFor(sessionId: string): Map<string, Cached> {
  let m = memos.get(sessionId)
  if (!m) {
    m = new Map()
    // One session's memo is enough: a tab that visits many sessions must not keep them all.
    memos.clear()
    memos.set(sessionId, m)
  }
  return m
}

/** What a turn's rendering depends on: the bundle's fold inputs, as a string. */
function foldKey(bundle: FoldBundle, running: boolean): string {
  return [bundle.version, bundle.level, running, bundle.replaced.size, bundle.anchor?.key ?? '', bundle.anchor?.step ?? '', bundle.pinned.join(',')].join('\u0002')
}

/**
 * Whether a cached render still stands: the same fold inputs, and this turn's rows
 * unchanged element-wise by reference.
 *
 * Rows must be compared, not assumed: `messageRows` builds a fresh array every tick,
 * and comparing only the bundle would serve pre-change rows for a turn that grew. Row
 * objects *are* stable (`piecesOf`/`stepsCache` WeakMaps, and the live row memoised in
 * `session.ts`), so reference identity is enough and nothing is re-derived or hashed —
 * in particular no override ids, which embed model-authored `tool_use` ids.
 */
function sameTurn(cached: Cached, turn: Turn, key: string): boolean {
  if (cached.key !== key || cached.source.length !== turn.rows.length) return false
  return turn.rows.every((r, i) => cached.source[i] === r)
}

/** Forget every memo, for tests that mount a fresh world. */
export function resetRenderMemoForTests(): void {
  memos.clear()
}
