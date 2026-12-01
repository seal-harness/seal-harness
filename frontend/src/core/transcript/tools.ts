/**
 * The tools a session's agent used, from the transcript entries: each tool
 * use as the response that asked for it records it, and each result as the
 * next request carries it.
 *
 * Tool input and results may hold anything a tool read or ran, so what is
 * shown of them is little: one short line of the input and the first line
 * of the result, as plain text. A tool that handles secrets shows neither.
 */

import type { WireEntry } from '../wire/entry'
import { tryParsePayload } from './rows'

/** Tools whose input and results are never shown. */
const HIDDEN = new Set(['SECRET_MANAGE'])

/** The input fields that say what a tool did, most telling first. */
const TELLING = ['command', 'cmd', 'file_path', 'path', 'pattern', 'query', 'url', 'question', 'action', 'name', 'id']

const LINE = 120

/** One line of at most LINE characters. */
export function oneLine(text: string): string {
  const flat = text.replace(/\s+/g, ' ').trim()
  return flat.length > LINE ? `${flat.slice(0, LINE - 1)}…` : flat
}

/** One short line of a tool's input: its most telling text field. */
export function inputLine(name: string, input: unknown): string {
  if (HIDDEN.has(name) || typeof input !== 'object' || input === null) return ''
  const o = input as Record<string, unknown>
  for (const k of TELLING) {
    const v = o[k]
    if (typeof v === 'string' && v.trim()) return oneLine(v)
  }
  return ''
}

/** The first line of a result with text, marked when there is more. */
export function resultLine(name: string, text: string): string | null {
  if (HIDDEN.has(name)) return null
  const lines = text.split('\n').filter((l) => l.trim())
  const first = lines[0]
  if (first === undefined) return ''
  const line = oneLine(first)
  return lines.length > 1 && !line.endsWith('…') ? `${line} …` : line
}

/** A tool use, as the response that asked for it records it. */
export type Call = { id: string; name: string; input: unknown; entry: string; at: string }
/** A tool result, as the next request records it. */
export type Result = { id: string; text: string; failed: boolean; entry: string; at: string }

type Block = { type?: unknown; id?: unknown; name?: unknown; input?: unknown; tool_use_id?: unknown; content?: unknown; is_error?: unknown }

function blocks(v: unknown): Block[] {
  return Array.isArray(v) ? (v.filter((b) => typeof b === 'object' && b !== null) as Block[]) : []
}

function resultText(content: unknown): string {
  if (typeof content === 'string') return content
  return blocks(content)
    .flatMap((b) => (b.type === 'text' && typeof (b as { text?: unknown }).text === 'string' ? [(b as { text: string }).text] : []))
    .join('\n')
}

function exitCode(text: string): number | null {
  const m = /\[exit code:\s*(\d+)\]\s*$/.exec(text)
  return m ? Number(m[1]) : null
}

/** The tool uses a response asked for, in order. */
export function callsOf(e: WireEntry): Call[] {
  if (e.direction !== 'response' || e.internal === true) return []
  const p = tryParsePayload(e.payload)
  return blocks(p?.content).flatMap((b) =>
    b.type === 'tool_use' && typeof b.id === 'string' && typeof b.name === 'string' && b.name
      ? [{ id: b.id, name: b.name, input: b.input, entry: e.id, at: e.timestamp }]
      : [],
  )
}

/** The tool results a request carries, in order. */
export function resultsOf(e: WireEntry): Result[] {
  if (e.direction !== 'request' || e.internal === true) return []
  const p = tryParsePayload(e.payload)
  const messages = Array.isArray(p?.messages) ? (p.messages as { role?: unknown; content?: unknown }[]) : []
  return messages
    .filter((m) => m?.role === 'user')
    .flatMap((m) => blocks(m.content))
    .flatMap((b) => {
      if (b.type !== 'tool_result' || typeof b.tool_use_id !== 'string') return []
      const text = resultText(b.content)
      const code = exitCode(text)
      return [{ id: b.tool_use_id, text, failed: b.is_error === true || (code !== null && code !== 0), entry: e.id, at: e.timestamp }]
    })
}
