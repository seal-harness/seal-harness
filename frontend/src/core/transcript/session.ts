/**
 * One session's transcript as its page shows it: the newest entries loaded
 * over HTTP, turned into message rows.
 *
 *   const t = openTranscript(ports, sessionId)
 *   t.get()          loading / failed / ready with rows (none: the session is empty)
 *   t.subscribe(fn)
 *   t.retry()        load again after a failure
 *
 * `get()` returns the same object until something visible changes. Once
 * rows are shown, a failed or damaged reload leaves them as they are.
 */

import type { Ports } from '../ports'
import { createResource, type Resource } from '../resources/resource'
import type { Store } from '../store'
import type { WireEntry } from '../wire/entry'
import { getTranscript } from './load'
import { messageRows, type MessageRow } from './messages'

export type TranscriptView =
  | { phase: 'loading' }
  | { phase: 'failed'; message: string }
  | { phase: 'ready'; rows: readonly MessageRow[] }

const LOADING: TranscriptView = { phase: 'loading' }

export function openTranscript(ports: Ports, sessionId: string): Store<TranscriptView> & { retry(): void } {
  const loaded = createResource(() => getTranscript(ports, sessionId))
  let seen: Resource<WireEntry[]> | null = null
  let view: TranscriptView = LOADING

  const viewOf = (r: Resource<WireEntry[]>): TranscriptView => {
    if (r.data !== undefined) {
      const rows = messageRows(sessionId, r.data)
      return view.phase === 'ready' && view.rows.length === rows.length && view.rows.every((row, i) => row === rows[i])
        ? view
        : { phase: 'ready', rows }
    }
    if (r.phase === 'failed') return { phase: 'failed', message: r.error.message }
    return LOADING
  }

  return {
    get() {
      const r = loaded.get()
      if (r !== seen) {
        seen = r
        view = viewOf(r)
      }
      return view
    },
    subscribe: loaded.subscribe,
    retry: loaded.reload,
  }
}
