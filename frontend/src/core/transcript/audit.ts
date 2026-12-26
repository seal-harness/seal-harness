/**
 * What a session's record holds, exactly: an entry as stored, read as JSON
 * with JSON held inside strings opened up, and links to any row.
 */

import type { WireEntry } from '../wire/entry'
import type { TranscriptRow } from './messages'

/** The entry as stored on disk; its payload when there is no stored line. */
export function entryJson(e: WireEntry): string {
  if (e.raw) return e.raw
  return typeof e.payload === 'string' ? e.payload : JSON.stringify(e.payload, null, 2)
}

const DEPTH = 8

/** The value with strings that hold a JSON object or array replaced by what they hold. */
export function expandEmbedded(value: unknown, depth = 0): unknown {
  if (depth > DEPTH) return value
  if (typeof value === 'string') {
    const t = value.trim()
    if (!t.startsWith('{') && !t.startsWith('[')) return value
    try {
      const inner: unknown = JSON.parse(value)
      return inner !== null && typeof inner === 'object' ? expandEmbedded(inner, depth + 1) : value
    } catch {
      return value
    }
  }
  if (Array.isArray(value)) return value.map((v) => expandEmbedded(v, depth + 1))
  if (value !== null && typeof value === 'object') {
    return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, expandEmbedded(v, depth + 1)]))
  }
  return value
}

/** The text read as JSON (undefined when it is not) and as indented text. */
export function readJson(text: string): { value: unknown; pretty: string } {
  try {
    const value = expandEmbedded(JSON.parse(text))
    return { value, pretty: JSON.stringify(value, null, 2) }
  } catch {
    return { value: undefined, pretty: text }
  }
}

const PREVIEW_FIELDS = ['name', 'description', 'title', 'id']
const PREVIEW_MAX = 60

const cut = (s: string, n: number) => (s.length > n ? `${s.slice(0, n)}…` : s)
const plural = (n: number, one: string) => `${n} ${n === 1 ? one : `${one}s`}`

/** One line for a closed value: its size, and a few telling fields of an object. */
export function jsonPreview(value: unknown): string {
  if (value === null) return 'null'
  if (Array.isArray(value)) return value.length === 0 ? '[]' : `[${plural(value.length, 'item')}]`
  if (typeof value === 'object') {
    const o = value as Record<string, unknown>
    const n = Object.keys(o).length
    if (n === 0) return '{}'
    const named = PREVIEW_FIELDS.flatMap((k) => (typeof o[k] === 'string' || typeof o[k] === 'number' ? [`${k}: ${JSON.stringify(cut(String(o[k]), PREVIEW_MAX))}`] : []))
    return [`{${plural(n, 'key')}}`, ...named].join(' ')
  }
  if (typeof value === 'string') return value.includes('\n') ? `"${cut(value.split('\n')[0] ?? '', 80)}…"` : JSON.stringify(value)
  return String(value)
}

/** The row a link leads to, and the step in it when the link names a step. */
export function anchorTarget(rows: readonly TranscriptRow[], anchor: string): { key: string; step: string | null } | null {
  for (const r of rows) {
    if (r.key === anchor) return { key: r.key, step: null }
    if (r.kind === 'steps') {
      const s = r.steps.find((x) => x.anchor === anchor)
      if (s) return { key: r.key, step: s.key }
    }
  }
  return null
}

/** The page's address with the link to `anchor` in place of any it had. */
export function permalink(href: string, anchor: string): string {
  const at = href.indexOf('#')
  return `${at < 0 ? href : href.slice(0, at)}#${encodeURIComponent(anchor)}`
}

/** The anchor an address's fragment names; null when there is none or it can't be read. */
export function anchorFromHash(hash: string): string | null {
  const raw = hash.startsWith('#') ? hash.slice(1) : hash
  if (!raw) return null
  try {
    return decodeURIComponent(raw)
  } catch {
    return null
  }
}
