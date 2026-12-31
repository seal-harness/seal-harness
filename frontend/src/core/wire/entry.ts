/**
 * Transcript entries as the gateway sends them, over HTTP and in stream
 * frames. `decodeEntry` checks every field: an entry with a damaged field is
 * rejected whole, never half-used. Nullable fields that are missing read as
 * null; a field of the wrong type is damage.
 */

import { fail, isNonEmptyString, isObj, ok, strOrNull, type Decoded } from './check'

export type WireEntry = {
  id: string
  /** ISO time; empty on the live reply. */
  timestamp: string
  direction: 'request' | 'response'
  /** Usually an object; older transcripts send it as a JSON string. */
  payload: Record<string, unknown> | string
  harness: string | null
  model: string | null
  /** The conversation length after this entry; null when unknown. */
  convLen: number | null
  channel: string | null
  userId: string | null
  internal: boolean | null
  /** The verbatim on-disk line; empty when there is none. */
  raw: string
  /** How a response ended (`stopped`, ...); left out when the gateway doesn't say. */
  outcome?: string
  /**
   * How each of this request's tool calls fared on a machine, by tool-call id.
   * {@link MachineFate.ran} is false when the call could not be dispatched
   * there, in which case `name` is the one that was asked for.
   */
  machines?: Record<string, MachineFate>
}

/** One tool call's fate on a machine. */
export type MachineFate = {
  name: string
  ran: boolean
}

export function decodeEntry(v: unknown): Decoded<WireEntry> {
  if (!isObj(v)) return fail('entry is not an object')
  const { id, timestamp, direction, payload, raw } = v
  if (!isNonEmptyString(id)) return fail('entry id')
  if (typeof timestamp !== 'string') return fail('entry timestamp')
  if (direction !== 'request' && direction !== 'response') return fail('entry direction')
  if (!isObj(payload) && typeof payload !== 'string') return fail('entry payload')
  if (typeof raw !== 'string') return fail('entry raw')
  const harness = strOrNull(v.harness)
  const model = strOrNull(v.model)
  const channel = strOrNull(v.channel)
  const userId = strOrNull(v.userId)
  if (harness === undefined || model === undefined || channel === undefined || userId === undefined) {
    return fail('entry text field')
  }
  const internal = v.internal ?? null
  if (internal !== null && typeof internal !== 'boolean') return fail('entry internal')
  const convLen = v.convLen ?? null
  if (convLen !== null && !(typeof convLen === 'number' && Number.isInteger(convLen) && convLen >= 0)) {
    return fail('entry convLen')
  }
  const outcome = strOrNull(v.outcome)
  if (outcome === undefined) return fail('entry outcome')
  const machines = decodeMachines(v.machines, direction)
  return ok({
    id, timestamp, direction, payload, harness, model, convLen, channel, userId, internal, raw,
    ...(outcome !== null ? { outcome } : {}),
    ...(machines !== null ? { machines } : {}),
  })
}

/** The longest machine name the machine pages allow. */
const MACHINE_NAME_MAX = 64
/** A bound on the tool-call id (a provider id, well under this in practice). */
const CALL_ID_MAX = 64
/** Keys that must never index the map — assigning one would touch the prototype. */
const UNSAFE_KEYS = new Set(['__proto__', 'constructor', 'prototype'])

/**
 * The machines map: keyed by tool-call id, each a `{name, ran}`. Only a
 * request entry carries it (it is the entry that answers the calls), and a
 * damaged pair is dropped rather than failing the entry — an enrichment
 * must not lose the transcript entry it rides on.
 */
function decodeMachines(v: unknown, direction: 'request' | 'response'): Record<string, MachineFate> | null {
  if (direction !== 'request' || !isObj(v)) return null
  const out: Record<string, MachineFate> = {}
  for (const [id, fate] of Object.entries(v)) {
    if (id.length === 0 || id.length > CALL_ID_MAX || UNSAFE_KEYS.has(id)) continue
    if (!isObj(fate)) continue
    const { name, ran } = fate
    if (!isNonEmptyString(name) || name.length > MACHINE_NAME_MAX) continue
    if (typeof ran !== 'boolean') continue
    out[id] = { name, ran }
  }
  return Object.keys(out).length > 0 ? out : null
}

/** Decodes a list, keeping the good entries in order and counting the rest. */
export function decodeEntryList(v: unknown): { entries: WireEntry[]; rejected: number } {
  if (!Array.isArray(v)) return { entries: [], rejected: 1 }
  const entries: WireEntry[] = []
  let rejected = 0
  for (const item of v) {
    const r = decodeEntry(item)
    if (r.ok) entries.push(r.value)
    else rejected++
  }
  return { entries, rejected }
}
