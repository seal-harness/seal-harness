import { tryParsePayload } from '../transcript/rows'
import { callsOf } from '../transcript/tools'
import type { AskOption } from '../wire/stream'
import type { Store } from '../store'
import type { WireEntry } from '../wire/entry'

/** A question the agent asked whose turn ended before an answer, e.g. when Seal restarted. */
export type OrphanedQuestion = { id: string; question: string; options: AskOption[] }

function optionsOf(v: unknown): AskOption[] {
  if (!Array.isArray(v)) return []
  return v.flatMap((o) => {
    if (typeof o !== 'object' || o === null) return []
    const { label, description } = o as Record<string, unknown>
    if (typeof label !== 'string' || !label.trim()) return []
    return [typeof description === 'string' && description ? { label, description } : { label }]
  })
}

/**
 * Whether a request went past a question: it carries a message from the
 * person or a tool result, or records the question's answer. A tool step
 * still waiting (no result) and a turn failure don't.
 */
function movedOn(e: WireEntry): boolean {
  const p = tryParsePayload(e.payload)
  if (!p) return false
  if (typeof p.op === 'object' && p.op !== null) return p.result !== null && p.result !== undefined
  const messages = Array.isArray(p.messages) ? (p.messages as { role?: unknown }[]) : []
  return messages.some((m) => m?.role === 'user')
}

/**
 * The agent's last question, when nothing came after it: no answer and no
 * new message. The gateway forgets open questions when it restarts, so such
 * a question can only be answered with a plain message, which starts a new
 * turn that sees it.
 */
export function orphanedQuestion(entries: readonly WireEntry[]): OrphanedQuestion | null {
  for (let i = entries.length - 1; i >= 0; i--) {
    const e = entries[i]!
    if (e.direction === 'request' && e.internal !== true && movedOn(e)) return null
    const call = callsOf(e).filter((c) => c.name === 'ASK_HUMAN').pop()
    if (!call) continue
    const input = typeof call.input === 'object' && call.input !== null ? (call.input as Record<string, unknown>) : {}
    const question = typeof input.question === 'string' ? input.question.trim() : ''
    return question ? { id: `orphan:${call.id}`, question, options: optionsOf(input.options) } : null
  }
  return null
}

/**
 * The orphaned question of a transcript as it changes; told only when the
 * question itself changes, not on every new row.
 */
export function followOrphan(transcript: Store<unknown> & { entries(): readonly WireEntry[] }): Store<OrphanedQuestion | null> {
  let current: OrphanedQuestion | null = null
  const read = () => {
    const next = orphanedQuestion(transcript.entries())
    if (next?.id !== current?.id) current = next
    return current
  }
  return {
    get: read,
    subscribe(fn) {
      return transcript.subscribe(() => {
        const was = current
        if (read() !== was) fn()
      })
    },
  }
}
