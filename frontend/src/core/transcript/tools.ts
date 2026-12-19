/**
 * The tools a session's agent used, from the transcript entries: each tool
 * use as the response that asked for it records it, and each result as the
 * next request carries it.
 *
 * Tool input and results may hold anything a tool read or ran, so what is
 * shown of them is little: one short line of the input and the first line
 * of the result, as plain text. A tool that handles secrets shows neither.
 */

import type { MachineFate, WireEntry } from '../wire/entry'
import type { ResultPart } from './fullResult'
import type { PartRef } from './load'
import { tryParsePayload } from './rows'

/** Tools whose input and results are never shown. */
export const HIDDEN: ReadonlySet<string> = new Set(['SECRET_MANAGE'])

/** The input fields that say what a tool did, most telling first. */
const TELLING = ['command', 'cmd', 'binary', 'file_path', 'path', 'pattern', 'query', 'url', 'question', 'action', 'name', 'id']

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

/** A tool's whole input as indented JSON; empty for a tool whose input is never shown, or no input. */
export function inputText(name: string, input: unknown): string {
  if (HIDDEN.has(name) || input === undefined || input === null) return ''
  if (typeof input === 'object' && Object.keys(input).length === 0) return ''
  return JSON.stringify(input, null, 2) ?? ''
}

/** The first line of a result with text, marked when there is more. */
export function resultLine(name: string, text: string): string | null {
  return HIDDEN.has(name) ? null : firstLine(text)
}

/** The first line with text, as one short line, marked when more follow; empty when there is none. */
export function firstLine(text: string): string {
  const lines = text.split('\n').filter((l) => l.trim())
  const first = lines[0]
  if (first === undefined) return ''
  const line = oneLine(first)
  return lines.length > 1 && !line.endsWith('…') ? `${line} …` : line
}

// The longest a call's label runs in a summary line.
const LABEL = 32

/**
 * What a tool use ran, in a word or two: the binary BIN_EXEC ran (its last
 * path segment), otherwise the tool's own name.
 */
export function callLabel(name: string, input: unknown): string {
  if (name !== 'BIN_EXEC' || typeof input !== 'object' || input === null) return name
  const binary = (input as { binary?: unknown }).binary
  if (typeof binary !== 'string') return name
  const file = (binary.trim().split('/').pop() ?? '').trim()
  if (!file) return name
  return file.length > LABEL ? `${file.slice(0, LABEL - 1)}…` : file
}

/** A tool use, as the response that asked for it records it. */
/** `convLen`: the conversation lines up to and including the entry, when known. */
export type Call = {
  id: string
  name: string
  input: unknown
  entry: string
  at: string
  convLen?: number
  /**
   * How this call fared on a machine: which one, and whether it ran there.
   * Absent when the transcript recorded none (an old session, a call that
   * never dispatched) — never inferred from the tool input.
   */
  machine?: MachineFate
}
/** A tool result, as the next request records it. */
export type Result = { id: string; text: string; parts: ResultPart[]; failed: boolean; entry: string; at: string; convLen?: number }

type Block = { type?: unknown; id?: unknown; name?: unknown; input?: unknown; tool_use_id?: unknown; content?: unknown; is_error?: unknown }

function blocks(v: unknown): Block[] {
  return Array.isArray(v) ? (v.filter((b) => typeof b === 'object' && b !== null) as Block[]) : []
}

const isCount = (v: unknown): v is number => typeof v === 'number' && Number.isInteger(v) && v >= 0

function refOf(v: unknown): PartRef | null {
  if (typeof v !== 'object' || v === null) return null
  const { entryId, block, part } = v as Record<string, unknown>
  return typeof entryId === 'string' && entryId && isCount(block) && isCount(part) ? { entryId, block, part } : null
}

/** A result's text parts; a part the server shortened says where the rest is. */
function resultParts(content: unknown): ResultPart[] {
  if (typeof content === 'string') return [{ text: content, more: null }]
  return blocks(content).flatMap((b) => {
    const p = b as { type?: unknown; text?: unknown; truncated?: unknown; totalBytes?: unknown; ref?: unknown }
    if (p.type !== 'text' || typeof p.text !== 'string') return []
    const ref = p.truncated === true ? refOf(p.ref) : null
    return [{ text: p.text, more: ref && isCount(p.totalBytes) ? { ref, totalBytes: p.totalBytes } : null }]
  })
}

function exitCode(text: string): number | null {
  const m = /\[exit code:\s*(\d+)\]\s*$/.exec(text)
  return m ? Number(m[1]) : null
}

const lines = (e: WireEntry) => (e.convLen !== null ? { convLen: e.convLen } : {})

/** The tool uses a response asked for, in order. */
export function callsOf(e: WireEntry): Call[] {
  if (e.direction !== 'response' || e.internal === true) return []
  const p = tryParsePayload(e.payload)
  return blocks(p?.content).flatMap((b) =>
    b.type === 'tool_use' && typeof b.id === 'string' && typeof b.name === 'string' && b.name
      ? [{ id: b.id, name: b.name, input: b.input, entry: e.id, at: e.timestamp, ...lines(e) }]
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
      const parts = resultParts(b.content)
      const text = parts.map((p) => p.text).join('\n')
      const code = exitCode(text)
      return [{ id: b.tool_use_id, text, parts, failed: b.is_error === true || (code !== null && code !== 0), entry: e.id, at: e.timestamp, ...lines(e) }]
    })
}
