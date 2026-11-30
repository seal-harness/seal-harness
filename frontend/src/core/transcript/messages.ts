/**
 * The messages a session page lists: who wrote each one, when, and its
 * text. Built on the transcript renderer; a row object stays the same while
 * its entry is unchanged, so React redraws only what changed.
 */

import type { WireEntry } from '../wire/entry'
import { rendererFor, type Message } from './rows'

export type MessageRow = {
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
  streaming: boolean
}

// A row depends only on its own entry, and entries never change once
// stored, so rows are kept per entry object.
const rowsOf = new WeakMap<WireEntry, MessageRow[]>()

function textOf(m: Message): string {
  return m.blocks.flatMap((b) => (b.text ? [b.text] : [])).join('\n\n')
}

function usageOf(e: WireEntry): number | null {
  const p = e.payload
  if (typeof p !== 'object') return null
  const u = p.usage as { input_tokens?: unknown; output_tokens?: unknown } | undefined
  if (typeof u !== 'object' || u === null) return null
  const n = (v: unknown) => (typeof v === 'number' && Number.isFinite(v) ? v : 0)
  return n(u.input_tokens) + n(u.output_tokens)
}

function toRow(m: Message, e: WireEntry): MessageRow | null {
  const text = textOf(m)
  if (!text) return null
  const at = e.timestamp
  if (m.id === `${e.id}-user`) {
    const sender = e.channel === null || e.channel === 'web' ? 'You' : m.agentName
    return { key: m.id, entry: e.id, from: 'you', sender, at, model: null, tokens: null, text, streaming: false }
  }
  if (m.id === e.id || m.id === `${e.id}-asst`) {
    return { key: m.id, entry: e.id, from: 'agent', sender: e.harness, at, model: e.model, tokens: usageOf(e), text, streaming: false }
  }
  return { key: m.id, entry: e.id, from: 'seal', sender: m.agentName, at, model: null, tokens: null, text, streaming: false }
}

/** The message rows for a session's entries, oldest first. */
export function messageRows(sessionId: string, entries: readonly WireEntry[]): MessageRow[] {
  if (entries.some((e) => !rowsOf.has(e))) {
    const renderer = rendererFor(sessionId)
    renderer.update([...entries], sessionId)
    for (const e of entries) {
      if (rowsOf.has(e)) continue
      rowsOf.set(e, renderer.messagesFor(e.id).flatMap((m) => toRow(m, e) ?? []))
    }
  }
  return entries.flatMap((e) => rowsOf.get(e) ?? [])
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
