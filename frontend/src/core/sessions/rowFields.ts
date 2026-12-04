/**
 * What the second line of a row in the session list shows, chosen by the
 * person: which facts, and in which order. The choice is kept in this
 * browser (under the key today's app uses, so a choice made there carries
 * over).
 */

import type { KeyValuePort } from '../ports'
import { createStore, type WritableStore } from '../store'
import type { SessionInfo } from '../wire/session'
import { providerName } from './agentName'
import { originParts } from './list'

export type RowField = 'provider' | 'model' | 'repo' | 'channel' | 'agent' | 'machine'

export const ROW_FIELD_LABELS: Record<RowField, string> = {
  provider: 'Provider',
  model: 'Model',
  repo: 'Repository',
  channel: 'Where it came from',
  agent: 'Agent',
  machine: 'Machine',
}

/** Every field, in the order the chooser lists the ones not shown. */
export const ALL_ROW_FIELDS: readonly RowField[] = ['provider', 'model', 'repo', 'channel', 'agent', 'machine']

/** Where a session came from, its repository, and the machine when it isn't this one. */
export const DEFAULT_ROW_FIELDS: readonly RowField[] = ['channel', 'repo', 'machine']

const KEY = 'seal.tabLineFields'

const isField = (v: unknown): v is RowField => typeof v === 'string' && (ALL_ROW_FIELDS as readonly string[]).includes(v)

/** A remembered choice; the default when there is none or it is broken (not a list, empty, or a field twice). */
export function parseRowFields(raw: string | null): RowField[] {
  let parsed: unknown
  try { parsed = raw === null ? null : JSON.parse(raw) } catch { parsed = null }
  if (!Array.isArray(parsed)) return [...DEFAULT_ROW_FIELDS]
  const fields = parsed.filter(isField)
  if (fields.length === 0 || new Set(fields).size !== fields.length) return [...DEFAULT_ROW_FIELDS]
  return fields
}

/** Turns a field on (at the end) or off; the last field shown stays on. */
export function toggleField(fields: readonly RowField[], field: RowField): RowField[] {
  if (!fields.includes(field)) return [...fields, field]
  return fields.length <= 1 ? [...fields] : fields.filter((f) => f !== field)
}

/** Moves a shown field one place up (-1) or down (1); not past either end. */
export function moveField(fields: readonly RowField[], field: RowField, step: 1 | -1): RowField[] {
  const at = fields.indexOf(field)
  const to = at + step
  if (at < 0 || to < 0 || to >= fields.length) return [...fields]
  const next = [...fields]
  next[at] = next[to]!
  next[to] = field
  return next
}

/** `claude-sonnet-4-20250514` → `sonnet-4`; other names stay as they are. */
function shortModel(model: string): string {
  return /claude-(\w+-\d+)/.exec(model)?.[1] ?? model
}

export type RowPart = { field: RowField; text: string; title?: string }

/** The chosen fields' words for one session, in order; a field the session has nothing for is left out. */
export function rowParts(s: SessionInfo, fields: readonly RowField[]): RowPart[] {
  const o = originParts(s)
  const part = (field: RowField): RowPart | null => {
    switch (field) {
      case 'provider': { const p = providerName(s); return p ? { field, text: p, title: `Provider: ${p}` } : null }
      case 'model': return s.model ? { field, text: shortModel(s.model), title: `Model: ${s.model}` } : null
      case 'repo': return o.repo ? { field, text: o.repo, ...(s.repoUrl ? { title: s.repoUrl } : {}) } : null
      case 'channel': return { field, text: o.from }
      case 'agent': return s.agent ? { field, text: s.agent, title: `Agent: ${s.agent}` } : null
      // This machine (`local`) goes without saying.
      case 'machine': return o.machine && o.machine !== 'local' ? { field, text: `on ${o.machine}` } : null
    }
  }
  return fields.map(part).filter((p): p is RowPart => p !== null)
}

/** The choice for this browser: read once, kept on every change. */
export function createRowFields(storage: KeyValuePort): WritableStore<RowField[]> {
  const store = createStore<RowField[]>(parseRowFields(storage.get(KEY)))
  const set = (fields: RowField[]) => {
    try { storage.set(KEY, JSON.stringify(fields)) } catch { /* kept for this page only */ }
    store.set(fields)
  }
  return { get: store.get, subscribe: store.subscribe, set, update: (fn) => set(fn(store.get())) }
}
