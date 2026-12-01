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
  return ok({ id, timestamp, direction, payload, harness, model, convLen, channel, userId, internal, raw, ...(outcome !== null ? { outcome } : {}) })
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
