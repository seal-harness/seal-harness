import { request, type Result } from '../api/client'
import { DecodeError } from '../decode'
import type { Ports } from '../ports'
import { decodeEntryList, type WireEntry } from '../wire/entry'

/** How many of the newest entries a session page loads first. */
export const FIRST_LOAD = 50

/** A body that isn't a list is damaged as a whole; single damaged entries are left out. */
function entryList(v: unknown): WireEntry[] {
  if (!Array.isArray(v)) throw new DecodeError('transcript: expected a list')
  return decodeEntryList(v).entries
}

/** How many bytes of a long tool-result part a page asks for at first. */
export const PREVIEW_BYTES = 16_384

/** Asks for long tool results shortened; only for a server that offers it. */
const PREVIEW_QUERY = `preview_bytes=${PREVIEW_BYTES}`

/** The session's newest entries, oldest first. */
export const getTranscript = (ports: Ports, sessionId: string, previews = false): Promise<Result<WireEntry[]>> =>
  request(ports, { method: 'GET', path: `/api/sessions/${encodeURIComponent(sessionId)}/transcript?limit=${FIRST_LOAD}${previews ? `&${PREVIEW_QUERY}` : ''}` }, entryList)

/**
 * Every entry of the session, oldest first. The transcript route can only
 * give the newest entries or all of them, so earlier messages come from
 * this one load and the page shows them in parts.
 */
export const getWholeTranscript = (ports: Ports, sessionId: string, previews = false): Promise<Result<WireEntry[]>> =>
  request(ports, { method: 'GET', path: `/api/sessions/${encodeURIComponent(sessionId)}/transcript${previews ? `?${PREVIEW_QUERY}` : ''}` }, entryList)
