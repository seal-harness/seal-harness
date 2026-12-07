/**
 * Decisions in a session: a question its agent asked and the answer given,
 * or an approval decided. Each says only what the transcript records:
 * what was asked or approved, the outcome, and when.
 */

import type { WireEntry } from '../wire/entry'
import { markdownPreview } from '../markdown/parse'
import { tryParsePayload } from './rows'
import { inputLine, oneLine, type Call, type Result } from './tools'

/** A question that was answered, or an approval that was decided. */
export type DecisionRow = {
  kind: 'decision'
  key: string
  entry: string
  /** When it was decided. */
  at: string
  streaming: false
  /** "Answered", "Not answered", "Allowed once", "Allowed for this session", "Always allowed", "Rejected". */
  outcome: string
  ok: boolean
  /** The question asked; null on an approval, or when the question is not loaded. */
  question: string | null
  /**
   * The question as one line of plain words, for the row's closed state; null
   * on an approval, and when there is no question. Kept here rather than
   * derived in the view so the row object stays stable across renders.
   */
  preview: string | null
  /** The answer given; null when there was none. */
  answer: string | null
  /** The tool an approval was for; null on a question. */
  tool: string | null
  /** One short line of what the tool was to do; empty when there is nothing safe to say. */
  input: string
  /** How many conversation lines a fork made at this answer copies; left out where a fork can't start. */
  forkAt?: number
}

const SCOPES: Record<string, [string, boolean]> = {
  once: ['Allowed once', true],
  for_session: ['Allowed for this session', true],
  always: ['Always allowed', true],
  rejected: ['Rejected', false],
}

/** The decision an approval entry records; null for any other entry. */
export function approvalOf(e: WireEntry): DecisionRow | null {
  if (e.direction !== 'request' || e.internal === true) return null
  const p = tryParsePayload(e.payload)
  const approval = p?.approval as { scope?: unknown } | undefined
  if (typeof approval !== 'object' || approval === null) return null
  const scope = typeof approval.scope === 'string' ? approval.scope : ''
  const [outcome, ok] = SCOPES[scope] ?? [scope ? `Decided: ${oneLine(scope)}` : 'Decided', true]
  const op = p?.op as { name?: unknown } | undefined
  const tool = typeof op?.name === 'string' && op.name ? op.name : 'a tool'
  return {
    kind: 'decision', key: `${e.id}-approval`, entry: e.id, at: e.timestamp, streaming: false,
    outcome, ok, question: null, preview: null, answer: null, tool, input: inputLine(tool, p?.input),
  }
}

/**
 * The results the gateway gives a question that closed without an answer
 * (Stop, a timeout, a cancel). They are not errors to the model, so only
 * their exact text tells them apart from an answer.
 */
const NO_ANSWER = new Set(['(cancelled — no answer given)', '(timed out — no answer given)', '(no answer given)'])

/** An answered question: what was asked, and the answer, or that there was none. */
export function answerRow(call: Call | undefined, result: Result, key: string): DecisionRow {
  const q = (call?.input as { question?: unknown } | undefined)?.question
  const answered = !result.failed && !NO_ANSWER.has(result.text.trim())
  const question = typeof q === 'string' && q.trim() ? q : null
  return {
    kind: 'decision', key, entry: result.entry, at: result.at, streaming: false,
    outcome: answered ? 'Answered' : 'Not answered', ok: answered,
    question,
    preview: question === null ? null : markdownPreview(question),
    answer: answered ? result.text : null,
    tool: null, input: '',
    ...(result.convLen !== undefined ? { forkAt: result.convLen } : {}),
  }
}
