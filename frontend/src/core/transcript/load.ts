import { request, requestAnswer, type Result } from '../api/client'
import { DecodeError, nullable, num, obj, str } from '../decode'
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

/** The most one part of a tool result asked for may hold. */
export const PART_BYTES = 262_144

/** Asks for long tool results shortened; only for a server that offers it. */
const PREVIEW_QUERY = `preview_bytes=${PREVIEW_BYTES}`

/**
 * The session's newest entries, oldest first, and whether there are entries
 * before them. Seal says so itself: the page can hold fewer than asked for
 * and still not reach back to the start, as some entries are not shown.
 * Without its word, only a full page may have more before it.
 */
export type TranscriptPage = { entries: WireEntry[]; more: boolean }

export const getTranscript = (ports: Ports, sessionId: string, previews = false): Promise<Result<TranscriptPage>> =>
  requestAnswer(
    ports,
    { method: 'GET', path: `/api/sessions/${encodeURIComponent(sessionId)}/transcript?limit=${FIRST_LOAD}${previews ? `&${PREVIEW_QUERY}` : ''}` },
    (body, res) => {
      const entries = entryList(body)
      return { entries, more: res.hasMore ?? entries.length >= FIRST_LOAD }
    },
  )

/**
 * Every entry of the session, oldest first. The transcript route can only
 * give the newest entries or all of them, so earlier messages come from
 * this one load and the page shows them in parts.
 */
export const getWholeTranscript = (ports: Ports, sessionId: string, previews = false): Promise<Result<WireEntry[]>> =>
  request(ports, { method: 'GET', path: `/api/sessions/${encodeURIComponent(sessionId)}/transcript${previews ? `?${PREVIEW_QUERY}` : ''}` }, entryList)

/** Where a shortened tool-result part is: its entry, its tool result there, and the part. */
export type PartRef = { entryId: string; block: number; part: number }

/** One part of a tool result's text, by UTF-8 byte offset; `nextOffset` is null at the end. */
export type ResultSlice = { text: string; offset: number; nextOffset: number | null; totalBytes: number }

const resultSlice = obj<ResultSlice>({ text: str, offset: num, nextOffset: nullable(num), totalBytes: num })

/** The part of a shortened tool result from `offset`, at most PART_BYTES. */
export function getResultSlice(ports: Ports, sessionId: string, ref: PartRef, offset: number): Promise<Result<ResultSlice>> {
  const q = new URLSearchParams({
    entry: ref.entryId, block: String(ref.block), part: String(ref.part), offset: String(offset), limit: String(PART_BYTES),
  })
  return request(ports, { method: 'GET', path: `/api/sessions/${encodeURIComponent(sessionId)}/transcript/tool-result?${q}` }, resultSlice)
}

/** One slice of a tool-output log file from `offset`, at most PART_BYTES. */
export function getOutputSlice(ports: Ports, sessionId: string, file: string, offset: number): Promise<Result<ResultSlice>> {
  const q = new URLSearchParams({ file, offset: String(offset), limit: String(PART_BYTES) })
  return request(ports, { method: 'GET', path: `/api/sessions/${encodeURIComponent(sessionId)}/tool-output?${q}` }, resultSlice)
}
