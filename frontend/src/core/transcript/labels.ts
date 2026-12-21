/**
 * What a folded turn says it did, in one line: how long it took, how many steps
 * ran, and what ran — humanised, e.g. `seal-coder worked 44 s · 6 steps · read 2
 * files, ran make check`.
 *
 * Secrecy: this module derives labels **only from `Step`** — `Step.label` and
 * `Step.input` — and never from `Call.name` or `Call.input`. `stepOf` already
 * applies `HIDDEN` (a tool that handles secrets contributes no label, input,
 * result or parts), so consuming `Step` inherits that gate. Reading a `Call`
 * here would re-open the hole `HIDDEN` closes.
 *
 * Every clause is omitted rather than falsified: a turn that did nothing prints
 * no `0 steps`, and one whose times do not parse prints no duration.
 */

import { stepsText } from './steps'
import { oneLine } from './tools'
import type { Turn, TurnWorkParts } from './turns'

/** What a tool did, in a word, for a turn's summary line. */
const DID: Record<string, { one: string; many: string; verb: string }> = {
  FILE_READ: { one: 'file', many: 'files', verb: 'read' },
  FILE_WRITE: { one: 'file', many: 'files', verb: 'wrote' },
  FILE_PATCH: { one: 'file', many: 'files', verb: 'patched' },
  SEARCH_FILES: { one: 'search', many: 'searches', verb: 'searched' },
  BIN_EXEC: { one: 'command', many: 'commands', verb: 'ran' },
  SHELL_EXEC: { one: 'command', many: 'commands', verb: 'ran' },
  SETUP_REPO: { one: 'repository', many: 'repositories', verb: 'set up' },
}

/** How many distinct things a summary names before it counts the rest. */
const SHOWN = 4

/**
 * What ran, humanised: `read 2 files, ran make check`, or `ran make, read 2 files`.
 * Falls back to a tool's own name, clipped, so an unknown tool is named rather than dropped.
 */
export function whatRan(labels: readonly string[]): string {
  const verbs = new Map<string, number>()
  const plain = new Map<string, number>()
  for (const label of labels) {
    const known = DID[label]
    if (known) verbs.set(label, (verbs.get(label) ?? 0) + 1)
    else plain.set(label, (plain.get(label) ?? 0) + 1)
  }
  const parts: string[] = []
  for (const [name, count] of verbs) {
    const { one, many, verb } = DID[name]!
    parts.push(`${verb} ${count} ${count === 1 ? one : many}`)
  }
  for (const [label, count] of plain) {
    parts.push(count === 1 ? `ran ${oneLine(label)}` : `ran ${oneLine(label)} ×${count}`)
  }
  if (parts.length <= SHOWN) return parts.join(', ')
  return [...parts.slice(0, SHOWN), `and ${parts.length - SHOWN} more`].join(', ')
}

/** From the first row to the last, in ms; null when either end does not parse or the turn is one row. */
function spanMs(turn: Turn): number | null {
  if (turn.rows.length < 2) return null
  const first = Date.parse(turn.rows[0]!.at)
  const last = Date.parse(turn.rows[turn.rows.length - 1]!.at)
  if (Number.isNaN(first) || Number.isNaN(last)) return null
  return Math.max(0, last - first)
}

/** The turn's one-line summary, as data. */
export function turnWorkParts(turn: Turn): TurnWorkParts {
  const stepsRows = turn.rows.filter((r): r is Extract<typeof r, { kind: 'steps' }> => r.kind === 'steps')
  const steps = stepsRows.reduce((n, r) => n + r.steps.length, 0)
  const labels = stepsRows.flatMap((r) => r.steps.map((s) => s.label))
  const firstAgent = turn.rows.find((r) => r.kind === 'message' && r.from === 'agent') as
    | { sender: string | null }
    | undefined
  return {
    sender: firstAgent?.sender ?? 'Seal',
    ms: spanMs(turn),
    steps: steps > 0 ? steps : null,
    what: whatRan(labels),
  }
}

/** The count clause, or nothing when the turn ran no tools. */
export const countClause = (parts: TurnWorkParts): string => (parts.steps === null ? '' : stepsText(parts.steps))
