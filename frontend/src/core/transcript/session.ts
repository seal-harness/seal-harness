/**
 * One session's transcript as its page shows it: the newest entries loaded
 * over HTTP, turned into message rows.
 *
 *   const t = openTranscript(ports, sessionId)
 *   t.get()          the rows, oldest first; the same array until they change
 *   t.subscribe(fn)
 */

import type { Ports } from '../ports'
import { createResource, type Resource } from '../resources/resource'
import type { Store } from '../store'
import type { WireEntry } from '../wire/entry'
import { getTranscript } from './load'
import { messageRows, type MessageRow } from './messages'

export type TranscriptView = { rows: readonly MessageRow[] }

export function openTranscript(ports: Ports, sessionId: string): Store<TranscriptView> {
  const loaded = createResource(() => getTranscript(ports, sessionId))
  let seen: Resource<WireEntry[]> | null = null
  let view: TranscriptView = { rows: [] }
  return {
    get() {
      const r = loaded.get()
      if (r !== seen) {
        seen = r
        if (r.data !== undefined) view = { rows: messageRows(sessionId, r.data) }
      }
      return view
    },
    subscribe: loaded.subscribe,
  }
}
