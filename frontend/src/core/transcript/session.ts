/**
 * One session's transcript as its page shows it: the newest entries loaded
 * over HTTP, then kept live from the stream, as message rows.
 *
 *   const t = openTranscript(ports, sessionId, live)
 *   t.get()          loading / failed / ready with rows (none: the session is empty)
 *   t.subscribe(fn)
 *   t.retry()        load again after a failure
 *   t.loadOlder()    load the messages before the first one shown
 *   t.activate()     the session is shown again: take the live focus back
 *   t.entries()      the finished entries held, oldest first
 *   t.retryGap()     load missed updates again after that failed
 *
 * The session starts streaming once its entries are loaded, replaying from
 * the newest loaded one, so nothing is missed and nothing lands out of
 * order. The reply being written is the last row; it keeps its key while it
 * grows, until the finished entry takes its place.
 *
 * `isOpen` says whether the session is the one shown: a load that ends
 * after the person moved on keeps its entries but leaves the live focus
 * where it is, so `activate()` takes it when the session is shown again,
 * streaming from the newest entry held.
 *
 * `get()` returns the same object until something visible changes. Once
 * rows are shown, a failed or damaged reload leaves them as they are.
 *
 * Earlier messages: the first load holds the newest entries; when Seal
 * says it left some out (or, without its word, when it was full) there may
 * be more. `loadOlder()` loads the whole session once (the
 * transcript route has no paging by position) and keeps the entries before
 * the first loaded one, so `older` goes more, loading, then start, or
 * failed with the rows left as they were.
 */

import type { Ports } from '../ports'
import { createResource, type Resource } from '../resources/resource'
import type { Store } from '../store'
import type { LiveConnection } from '../stream/live'
import type { GapState, LiveReply, SessionStream } from '../stream/reduce'
import { emptySession } from '../stream/reduce'
import type { WireEntry } from '../wire/entry'
import { createStore } from '../store'
import { perf } from '../perf/perf'
import { getTranscript, getWholeTranscript } from './load'
import { messageRows, type MessageRow, type TranscriptRow } from './messages'
import { withNotices } from './notices'

/** Whether there are messages before the first one loaded. */
export type OlderState = 'more' | 'loading' | 'failed' | 'start'

export type TranscriptView =
  | { phase: 'loading' }
  | { phase: 'failed'; message: string }
  /**
   * `gap`: updates the stream missed are loading, or failed to load.
   * `replaced`: finished replies seen being written, for `drawKey`.
   */
  | { phase: 'ready'; rows: readonly TranscriptRow[]; older: OlderState; gap: GapState; replaced: ReadonlyMap<string, string> }

export type TranscriptStore = Store<TranscriptView> & {
  retry(): void
  loadOlder(): void
  retryGap(): void
  /** A held entry by id, to show it as recorded; left out where entries can't be shown. */
  entry?(id: string): WireEntry | undefined
}

/** A transcript that can be kept while another session is shown. */
export type HeldTranscript = TranscriptStore & { activate(): void; entries(): readonly WireEntry[] }

const LOADING: TranscriptView = { phase: 'loading' }

function liveRow(live: LiveReply): MessageRow {
  const e = live.entry
  return { kind: 'message', key: live.key, entry: null, from: 'agent', sender: e.harness, at: e.timestamp, model: e.model, tokens: null, text: live.text, streaming: true }
}

/**
 * The key a row is drawn under: a finished reply keeps the key it had while
 * it was written, so the page keeps its element (focus, selection) when it
 * finishes. `row.key` stays the entry's own, the same as after a reload.
 */
export function drawKey(row: TranscriptRow, replaced: ReadonlyMap<string, string>): string {
  return (row.kind === 'message' && row.from === 'agent' && row.entry !== null && replaced.get(row.entry)) || row.key
}

function sameRows(a: readonly TranscriptRow[], b: readonly TranscriptRow[]): boolean {
  return a.length === b.length && a.every((row, i) => row === b[i])
}

export function openTranscript(
  ports: Ports,
  sessionId: string,
  live: LiveConnection,
  isOpen: () => boolean = () => true,
): HeldTranscript {
  let stream: Store<SessionStream> | null = null
  // Told when the stream store appears, after the first load.
  const streamListeners = new Set<() => void>()
  let newestLoaded: string | undefined
  let hasLoaded = false
  // Whether Seal said the first load left out earlier entries.
  let firstMore = true
  const focus = () => {
    stream = live.openSession(sessionId, newestLoaded)
    streamListeners.forEach((fn) => fn())
  }
  const loaded = createResource(async () => {
    const done = perf.begin('transcript.load')
    const r = await getTranscript(ports, sessionId, live.previews())
    if (!r.ok) return r
    const entries = r.value.entries
    done(entries.length)
    firstMore = r.value.more
    live.addEntries(sessionId, entries)
    newestLoaded = entries[entries.length - 1]?.id
    hasLoaded = true
    if (isOpen()) focus()
    return { ok: true as const, value: entries }
  })

  type Older = { state: OlderState; entries: readonly WireEntry[] }
  const older = createStore<Older>({ state: 'more', entries: [] })
  const loadOlder = async () => {
    const was = older.get()
    const first = stream?.get().entries[0]
    if ((was.state !== 'more' && was.state !== 'failed') || first === undefined) return
    older.set({ ...was, state: 'loading' })
    const done = perf.begin('transcript.loadOlder')
    const r = await getWholeTranscript(ports, sessionId, live.previews())
    if (!r.ok) {
      older.set({ ...was, state: 'failed' })
      return
    }
    done(r.value.length)
    const at = r.value.findIndex((e) => e.id === first.id)
    older.set({ state: 'start', entries: at > 0 ? r.value.slice(0, at) : [] })
  }

  const idle = emptySession(sessionId)
  let seen: [Resource<WireEntry[]>, SessionStream, Older] | null = null
  let liveSeen: LiveReply | null = null
  let liveMade: MessageRow | null = null
  let view: TranscriptView = LOADING

  const viewOf = (r: Resource<WireEntry[]>, s: SessionStream, o: Older): TranscriptView => {
    const entries = o.entries.length > 0 ? [...o.entries, ...s.entries] : s.entries
    const built = perf.begin('transcript.rows')
    const rows = withNotices(messageRows(sessionId, entries), entries, s.notices)
    built(entries.length)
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
    // A first load with nothing before it holds the start of the session.
    const state = o.state === 'more' && r.data !== undefined && !firstMore ? 'start' : o.state
    const same = view.phase === 'ready' && view.older === state && view.gap === s.gap && view.replaced === s.replaced && sameRows(view.rows, rows)
    return same ? view : { phase: 'ready', rows, older: state, gap: s.gap, replaced: s.replaced }
  }

  const held = (): readonly WireEntry[] => {
    const now = stream?.get().entries ?? loaded.get().data ?? []
    const before = older.get().entries
    return before.length > 0 ? [...before, ...now] : now
  }

  return {
    get() {
      const r = loaded.get()
      const s = stream?.get() ?? idle
      const o = older.get()
      if (seen === null || seen[0] !== r || seen[1] !== s || seen[2] !== o) {
        seen = [r, s, o]
        view = viewOf(r, s, o)
      }
      return view
    },
    subscribe(fn) {
      const offLoaded = loaded.subscribe(fn)
      const offOlder = older.subscribe(fn)
      let offStream = stream?.subscribe(fn) ?? null
      const onStream = () => {
        offStream?.()
        offStream = stream?.subscribe(fn) ?? null
        fn()
      }
      streamListeners.add(onStream)
      return () => {
        offLoaded()
        offOlder()
        offStream?.()
        streamListeners.delete(onStream)
      }
    },
    retry: loaded.reload,
    loadOlder: () => void loadOlder(),
    activate() {
      if (hasLoaded) focus()
      else if (loaded.get().phase === 'failed') loaded.reload()
    },
    entries: held,
    retryGap: () => live.reloadSession(sessionId),
    entry: (id) => held().find((e) => e.id === id),
  }
}
