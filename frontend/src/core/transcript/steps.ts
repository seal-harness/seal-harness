/**
 * Tool uses in a row, between messages, as one row of steps: how many, how
 * many failed, and how long they took; opened, each step's name and a short
 * line of its input and result.
 */

import type { MachineFate } from '../wire/entry'
import type { ResultPart } from './fullResult'
import { callLabel, HIDDEN, inputLine, inputText, resultLine, type Call, type Result } from './tools'

/** One tool use and, once it is back, its result. */
export type Step = {
  key: string
  name: string
  /** What the step ran, for the closed row's summary: the binary for BIN_EXEC, else the name. */
  label: string
  /** One short line of the input; empty when there is nothing safe to say. */
  input: string
  /** The whole input as JSON; empty when there is nothing safe to show. */
  full: string
  /** The link fragment that leads to this step. */
  anchor: string
  /** The entry that asked for it. */
  entry: string
  /** The first line of the result; null until the result is back or when it is not shown. */
  result: string | null
  /** The whole result as sent, to show when opened; null when there is none to show. */
  parts: readonly ResultPart[] | null
  /** The result is back. */
  done: boolean
  failed: boolean
  /**
   * How many conversation lines a fork made at this step copies: up to its
   * result, or up to the reply that asked for it while no result is back.
   * Left out when unknown.
   */
  forkAt?: number
}

/** Tool uses in a row, between messages. */
export type StepsRow = {
  kind: 'steps'
  key: string
  /** The session the steps ran in. */
  sessionId: string
  /** The newest entry the steps came from. */
  entry: string
  /** When the first step began. */
  at: string
  streaming: false
  steps: readonly Step[]
  failed: number
  /** What ran, as a short line: "git ×2 · rg · FILE_READ". */
  ran: string
  /** From the first step to the last result; null while no result is back. */
  ms: number | null
  /**
   * The machine every step in this run ran on; null when the run has none
   * (a harness-internal call, or a transcript that recorded no machine).
   * Stated ONCE in the block's header rather than repeated per row.
   */
  machine: MachineFate | null
}

/** "1 step", "23 steps". */
export const stepsText = (n: number): string => `${n} ${n === 1 ? 'step' : 'steps'}`

/** How many different labels a summary line names before it counts the rest. */
const RAN_SHOWN = 4

/**
 * What ran, in one short line: each label once, a repeated one counted, the
 * first few named and the rest counted. Empty when there is nothing to say.
 */
export function ranText(labels: readonly string[]): string {
  const counts = new Map<string, number>()
  for (const label of labels) counts.set(label, (counts.get(label) ?? 0) + 1)
  const all = [...counts].map(([label, n]) => (n === 1 ? label : `${label} ×${n}`))
  if (all.length <= RAN_SHOWN) return all.join(' · ')
  const rest = labels.length - [...counts.values()].slice(0, RAN_SHOWN).reduce((a, b) => a + b, 0)
  return [...all.slice(0, RAN_SHOWN), `and ${rest} more`].join(' · ')
}

/** "under 1 s", "1.2 s", "42 s", "6 min 12 s", "1 h 5 min". */
export function durationText(ms: number): string {
  if (ms < 1000) return 'under 1 s'
  if (ms < 10_000) return `${(ms / 1000).toFixed(1)} s`
  const s = Math.round(ms / 1000)
  if (s < 60) return `${s} s`
  if (s < 3600) return `${Math.floor(s / 60)} min ${s % 60} s`
  return `${Math.floor(s / 3600)} h ${Math.floor((s % 3600) / 60)} min`
}

/** Where a fork at a tool use starts: after its result, or after the reply that asked for it. */
export function forkPoint(call: Call, result: Result | undefined): { forkAt?: number } {
  const at = result ? result.convLen : call.convLen
  return at !== undefined ? { forkAt: at } : {}
}

/** The step for a tool use and its result, once back. */
export function stepOf(call: Call, result: Result | undefined): Step {
  return {
    key: `${call.entry}-${call.id}`,
    name: call.name,
    label: callLabel(call.name, call.input),
    input: inputLine(call.name, call.input),
    full: inputText(call.name, call.input),
    anchor: `tc-${call.id}`,
    entry: call.entry,
    result: result ? resultLine(call.name, result.text) : null,
    parts: result && !HIDDEN.has(call.name) ? result.parts : null,
    done: result !== undefined,
    failed: result?.failed ?? false,
    ...forkPoint(call, result),
  }
}

/** Tool uses in a row as one steps row, from the first use to the newest result. */
export function stepsRow(sessionId: string, calls: readonly Call[], steps: readonly Step[], results: readonly (Result | undefined)[], newestEntry: string, machine: MachineFate | null = null): StepsRow {
  const first = calls[0]!
  const start = Date.parse(first.at)
  const ends = results.flatMap((r) => (r ? [Date.parse(r.at)] : [])).filter((t) => !Number.isNaN(t))
  const ms = ends.length > 0 && !Number.isNaN(start) ? Math.max(...ends) - start : null
  return {
    kind: 'steps', key: `steps-${first.entry}-${first.id}`, sessionId, entry: newestEntry, at: first.at, streaming: false,
    steps, failed: steps.filter((s) => s.failed).length, ran: ranText(steps.map((s) => s.label)), ms, machine,
  }
}
