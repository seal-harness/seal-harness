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

/** The session's newest entries, oldest first. */
export const getTranscript = (ports: Ports, sessionId: string): Promise<Result<WireEntry[]>> =>
  request(ports, { method: 'GET', path: `/api/sessions/${encodeURIComponent(sessionId)}/transcript?limit=${FIRST_LOAD}` }, entryList)
