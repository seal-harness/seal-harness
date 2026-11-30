/**
 * One session's transcript as its page shows it: the newest entries loaded
 * over HTTP, then kept live from the stream, as message rows.
 *
 *   const t = openTranscript(ports, sessionId, live)
 *   t.get()          loading / failed / ready with rows (none: the session is empty)
 *   t.subscribe(fn)
 *   t.retry()        load again after a failure
 *
 * The session starts streaming once its entries are loaded, replaying from
 * the newest loaded one, so nothing is missed and nothing lands out of
 * order. The reply being written is the last row; it keeps its key while it
 * grows, until the finished entry takes its place.
 *
 * `get()` returns the same object until something visible changes. Once
 * rows are shown, a failed or damaged reload leaves them as they are.
 */

import type { Ports } from '../ports'
import { createResource, type Resource } from '../resources/resource'
import type { Store } from '../store'
import type { LiveConnection } from '../stream/live'
import type { LiveReply, SessionStream } from '../stream/reduce'
import { emptySession } from '../stream/reduce'
import type { WireEntry } from '../wire/entry'
import { getTranscript } from './load'
import { messageRows, type MessageRow } from './messages'

export type TranscriptView =
  | { phase: 'loading' }
  | { phase: 'failed'; message: string }
  | { phase: 'ready'; rows: readonly MessageRow[] }

const LOADING: TranscriptView = { phase: 'loading' }

function liveRow(live: LiveReply): MessageRow {
  const e = live.entry
  return { key: live.key, from: 'agent', sender: e.harness, at: e.timestamp, model: e.model, tokens: null, text: live.text, streaming: true }
}

function sameRows(a: readonly MessageRow[], b: readonly MessageRow[]): boolean {
  return a.length === b.length && a.every((row, i) => row === b[i])
}

export function openTranscript(
  ports: Ports,
  sessionId: string,
  live: LiveConnection,
): Store<TranscriptView> & { retry(): void } {
  let stream: Store<SessionStream> | null = null
  // Told when the stream store appears, after the first load.
  const streamListeners = new Set<() => void>()
  const loaded = createResource(async () => {
    const r = await getTranscript(ports, sessionId)
    if (r.ok) {
      live.addEntries(sessionId, r.value)
      stream = live.openSession(sessionId, r.value[r.value.length - 1]?.id)
      streamListeners.forEach((fn) => fn())
    }
    return r
  })

  const idle = emptySession(sessionId)
  let seen: [Resource<WireEntry[]>, SessionStream] | null = null
  let liveSeen: LiveReply | null = null
  let liveMade: MessageRow | null = null
  let view: TranscriptView = LOADING

  const viewOf = (r: Resource<WireEntry[]>, s: SessionStream): TranscriptView => {
    const rows = messageRows(sessionId, s.entries)
    if (s.live !== null) {
      if (s.live !== liveSeen) {
        liveSeen = s.live
        liveMade = liveRow(s.live)
      }
      if (liveMade) rows.push(liveMade)
    }
    if (r.data === undefined && rows.length === 0) {
      return r.phase === 'failed' ? { phase: 'failed', message: r.error.message } : LOADING
    }
    return view.phase === 'ready' && sameRows(view.rows, rows) ? view : { phase: 'ready', rows }
  }

  return {
    get() {
      const r = loaded.get()
      const s = stream?.get() ?? idle
      if (seen === null || seen[0] !== r || seen[1] !== s) {
        seen = [r, s]
        view = viewOf(r, s)
      }
      return view
    },
    subscribe(fn) {
      const offLoaded = loaded.subscribe(fn)
      let offStream = stream?.subscribe(fn) ?? null
      const onStream = () => {
        offStream?.()
        offStream = stream?.subscribe(fn) ?? null
        fn()
      }
      streamListeners.add(onStream)
      return () => {
        offLoaded()
        offStream?.()
        streamListeners.delete(onStream)
      }
    },
    retry: loaded.reload,
  }
}
