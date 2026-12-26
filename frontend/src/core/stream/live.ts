/**
 * Keeps sessions live from the gateway's stream.
 *
 *   const live = createLiveConnection(ports, url)
 *   live.state                      Store<ConnState>: connecting / live / reconnecting / closed
 *   const s = live.openSession(id)  Store<SessionStream>; streams this session from now on
 *   live.addEntries(id, entries)    merge entries loaded over HTTP (duplicates are skipped)
 *   live.catchingUp                 Store<boolean>: missed updates of the open session are loading
 *   live.reloadSession(id)          load missed updates again after that failed
 *   live.onCatchUp(fn)              told when a session's missed updates start loading
 *   live.onFrame(fn)                every usable frame (lists, activity, changes...) for other parts
 *   live.previews()                 whether to ask for shortened tool results
 *   live.features                   Store<string[] | null>: what the server offers, from its latest hello
 *   live.reconnectNow(); live.close()
 *
 * Only one session streams at a time: `openSession` moves the focus. On each
 * (re)connect the focus is sent again with the newest finished entry's id,
 * so the server replays what was missed, and with the last event number
 * (`seq`) applied for the session and the server's restart id, so the
 * server says whether anything was missed (`sync`). A session with no entry
 * to replay after is focused from event 0: an entry stored after its first
 * load but before the server took the focus went only to the pages
 * following it then, and isn't replayed, so the `sync` says to load it.
 *
 * The replay isn't trusted to be complete. When the server says to resync
 * (in `sync` or `replay-end`), when it restarted, or when an event number
 * is skipped, the session's entries are loaded once over HTTP from the
 * newest one held before the gap, and merged in id order. While that load
 * runs, or after it failed, the session's `gap` says so. The same load reads
 * the session's state, so a reply whose turn ended meanwhile stops showing as
 * being written, and `onCatchUp` tells the other parts of the page (its
 * status, its questions) to load theirs again. A reconnect that can't send a
 * position (no event numbered yet) can't be checked, so it reloads too.
 *
 * A turn that failed writes its failure entry without sending it, so when
 * the open session's turn ends as failed its newest entries are loaded.
 *
 * Session stores publish at most once per drawn frame, however many frames
 * arrive.
 *
 * Long tool results are asked for shortened (`previewBytes` on the focus,
 * and on transcript loads) once a server has said it offers that
 * (`previews` in its hello). What the last hello said is kept in this
 * browser, so a page opened later asks from its first load on. When a hello
 * offers previews after the focus went without them, the focus is sent again
 * with them alone: no replay, no position.
 */

import type { Ports } from '../ports'
import { createFrameStore, createStore, type Store, type WritableStore } from '../store'
import { createStreamSocket, type ConnState, type SocketOptions } from '../connection/socket'
import { createLogSink, type LogLevel, type LogSend, type LogSink } from '../connection/log'
import { getTurnRunning } from '../api/sessions'
import { PREVIEW_BYTES, getTranscript, getWholeTranscript } from '../transcript/load'
import { focusMessage, type Frame } from '../wire/stream'
import type { WireEntry } from '../wire/entry'
import { perf } from '../perf/perf'
import { addEntries as mergeEntries, emptySession, lastEntryId, reduce, type GapState, type SessionStream } from './reduce'

export interface LiveConnection {
  state: Store<ConnState>
  /** Streams `sessionId`; `since` is the newest entry the caller already has. */
  openSession(sessionId: string, since?: string): Store<SessionStream>
  addEntries(sessionId: string, entries: readonly WireEntry[]): void
  /** True while missed updates of the open session are being loaded. */
  catchingUp: Store<boolean>
  /** Loads a session's missed updates again, after that failed. */
  reloadSession(sessionId: string): void
  /** Called with a session's id each time its missed updates start loading. */
  onCatchUp(fn: (sessionId: string) => void): () => void
  onFrame(fn: (f: Frame) => void): () => void
  /** Whether the server offers shortened tool results, as it last said. */
  previews(): boolean
  /** What the server offers, from its latest `hello`; null until one came. */
  features: Store<readonly string[] | null>
  reconnectNow(): void
  close(): void
}

/** Merges entries loaded over HTTP, timed for the performance panel. */
function addEntries(s: SessionStream, entries: readonly WireEntry[]): SessionStream {
  const done = perf.begin('transcript.merge')
  const next = mergeEntries(s, entries)
  done(entries.length)
  return next
}

type Focus = {
  id: string
  since: string | undefined
  /** The last event number applied for this session; null until one is known. */
  seq: number | null
  /** Waiting for the answer to the last focus before checking event numbers. */
  settling: 'none' | 'replay' | 'sync'
  /** The newest entry held when the last focus was sent. */
  anchor: string | undefined
  /** Missed updates were loaded for this focus: one (re)connect loads them once. */
  caughtUp: boolean
}

type SessionStore = WritableStore<SessionStream> & { working(): SessionStream }

export function createLiveConnection(
  ports: Ports,
  url: string,
  options: Partial<SocketOptions> = {},
  /** Joins this page's lines into one request per window; the page makes the request. */
  logSend: LogSend | null = ports.log === undefined ? null : (level, msg) => ports.log?.(level, msg),
): LiveConnection {
  // One sink for this page, shared with the socket, so a burst that spans
  // both leaves as a single request.
  const sink: LogSink | null = logSend === null ? null : createLogSink({ clock: ports.clock, send: logSend })
  const socket = createStreamSocket(ports, url, options, sink)
  const say = (level: LogLevel, msg: string) => {
    sink?.log(level, `[web] live ${msg}`)
  }
  const sessions = new Map<string, SessionStore>()
  const catchingUp = createStore(false)
  const features = createStore<readonly string[] | null>(null)
  // The newest entry held before each session's last gap: its reload loads from there.
  const gapFrom = new Map<string, string | undefined>()
  const catchUpFns = new Set<(sessionId: string) => void>()
  let focused: Focus | null = null
  let bootId: string | null = null
  let opens = 0
  let previews = rememberedPreviews(ports)
  // The focus sent on this connection asked for shortened results.
  let focusPreviewed = false

  const storeFor = (id: string) => {
    let s = sessions.get(id)
    if (!s) {
      s = createFrameStore(emptySession(id), ports.frames)
      sessions.set(id, s)
    }
    return s
  }

  const update = (s: SessionStore, next: SessionStream) => {
    if (next !== s.working()) s.set(next)
  }

  const setGap = (id: string, gap: GapState) => {
    const s = storeFor(id)
    if (s.working().gap !== gap) s.set({ ...s.working(), gap })
    catchingUp.set(focused !== null && storeFor(focused.id).working().gap === 'loading')
  }

  /** The entries after `from`: the newest page when it reaches back that far, else the whole transcript. */
  const loadAfter = async (id: string, from: string | undefined) => {
    const page = await getTranscript(ports, id, previews)
    if (!page.ok) return page
    const tail = { ok: true as const, value: page.value.entries }
    if (from === undefined || !page.value.more || tail.value.some((e) => e.id === from)) return tail
    // The newest page does not reach the anchor: this reads the whole
    // transcript, the expensive path that the reconnect storm multiplies.
    say('info', `catchup loading WHOLE transcript session=${id} anchor=${from}`)
    const whole = await getWholeTranscript(ports, id, previews)
    if (!whole.ok) return whole
    const at = whole.value.findIndex((e) => e.id === from)
    return { ok: true as const, value: at >= 0 ? whole.value.slice(at + 1) : whole.value }
  }

  /** Whether the session has a turn running, from its state route; null when that can't be read. */
  const turnRunning = async (id: string) => {
    const r = await getTurnRunning(ports, id)
    return r.ok ? r.value : null
  }

  /** Loads what the stream missed for `id`, once; a gap seen while loading adds nothing. */
  const reloadGap = (id: string, from: string | undefined) => {
    if (storeFor(id).working().gap === 'loading') return
    say('info', `catchup start session=${id} from=${from ?? 'none'}`)
    gapFrom.set(id, from)
    setGap(id, 'loading')
    catchUpFns.forEach((fn) => fn(id))
    void Promise.all([loadAfter(id, from), turnRunning(id)]).then(([r, running]) => {
      const s = storeFor(id)
      if (r.ok) update(s, addEntries(s.working(), r.value))
      // No turn runs, so nothing is being written: a reply left over from before is done.
      if (running === false && s.working().live !== null) update(s, { ...s.working(), live: null })
      say('info', `catchup done session=${id} ok=${r.ok} entries=${r.ok ? r.value.length : 0} running=${String(running)}`)
      setGap(id, r.ok ? 'none' : 'failed')
    })
  }

  /**
   * Loads what the focus missed, once per focus sent: a reconnect can be
   * told so several times (no position to send, a new restart id, a resync
   * in the replay or the sync), and each one may come after the load ended.
   */
  const catchUp = (f: Focus) => {
    if (f.caughtUp) return
    f.caughtUp = true
    reloadGap(f.id, f.anchor)
  }

  /**
   * A failed turn's failure entry is written after its `turn-error` and
   * never sent as an entry, so once the turn has ended the entries after
   * the newest held are loaded. Quietly: nothing was missed by the stream.
   */
  const loadFailure = (id: string) => {
    void loadAfter(id, lastEntryId(storeFor(id).working())).then((r) => {
      const s = storeFor(id)
      if (r.ok) update(s, addEntries(s.working(), r.value))
    })
  }

  const sendFocus = (reconnected = false) => {
    if (!focused) return
    const since = lastEntryId(storeFor(focused.id).working()) ?? focused.since
    // With nothing to replay after, the session's events so far are asked for
    // from 0: anything stored before this focus reached the server is then loaded.
    const position = focused.seq !== null && bootId !== null ? { bootId, afterSeq: focused.seq }
      : since === undefined ? { bootId, afterSeq: 0 }
      : undefined
    const sent = socket.send(focusMessage(focused.id, since, position, previews ? PREVIEW_BYTES : undefined))
    say('info', `focus ${sent ? 'sent' : 'NOT sent'} session=${focused.id} since=${since ?? 'none'} position=${position ? `afterSeq=${position.afterSeq}` : 'none'}`)
    if (!sent) return
    focusPreviewed = previews
    focused.anchor = since
    focused.caughtUp = false
    focused.settling = position ? 'sync' : since !== undefined ? 'replay' : 'none'
    // After a reconnect without a position, nothing can say what was missed.
    if (reconnected && !position) catchUp(focused)
  }

  /** Follows the focused session's event numbers; a skipped number is a gap. */
  const track = (f: Focus, frame: Frame) => {
    switch (frame.type) {
      case 'sync':
        bootId = frame.bootId
        f.seq = frame.seq
        f.settling = 'none'
        say('info', `sync session=${f.id} seq=${frame.seq} resync=${frame.resync}`)
        if (frame.resync) catchUp(f)
        return
      case 'replay-end':
        say('info', `replay-end session=${f.id} resync=${frame.resync}`)
        if (frame.resync) catchUp(f)
        if (f.settling === 'replay') {
          // Everything before this was replayed from disk; numbers count from the next event.
          f.settling = 'none'
          f.seq = null
        }
        return
    }
    if (!('seq' in frame) || frame.seq === undefined) return
    if (f.settling !== 'none' || f.seq === null) {
      f.seq = Math.max(f.seq ?? 0, frame.seq)
      return
    }
    if (frame.seq > f.seq + 1) {
      say('info', `seq gap session=${f.id} had=${f.seq} got=${frame.seq}`)
      reloadGap(f.id, lastEntryId(storeFor(f.id).working()))
    }
    if (frame.seq > f.seq) f.seq = frame.seq
  }

  socket.onOpen(() => {
    opens++
    focusPreviewed = false
    sendFocus(opens > 1)
  })
  socket.onFrame((f) => {
    if (f.type === 'hello') {
      features.set(f.features ?? [])
      const offered = f.features?.includes('previews') ?? false
      if (offered !== previews) {
        previews = offered
        rememberPreviews(ports, offered)
      }
      if (offered && focused && !focusPreviewed && socket.send(focusMessage(focused.id, undefined, undefined, PREVIEW_BYTES))) {
        focusPreviewed = true
      }
      const restarted = bootId !== null && f.bootId !== null && f.bootId !== bootId
      say('info', `hello bootId=${f.bootId ?? 'none'} features=${(f.features ?? []).join(',')} restarted=${restarted}`)
      if (f.bootId !== null) bootId = f.bootId
      if (restarted && focused) {
        focused.seq = null
        // A focus that carried a position gets a sync saying resync; otherwise reload now.
        if (focused.settling !== 'sync') catchUp(focused)
      }
      return
    }
    if (!('sessionId' in f)) return
    if (focused !== null && f.sessionId === focused.id) track(focused, f)
    const s = sessions.get(f.sessionId)
    if (s) update(s, reduce(s.working(), f))
    if (focused !== null && f.sessionId === focused.id && f.type === 'activity' && f.activity.kind === 'turn'
      && f.activity.state === 'ended' && f.activity.outcome === 'failed') loadFailure(f.sessionId)
  })

  return {
    state: socket.state,
    features,
    catchingUp,
    openSession(id, since) {
      const store = storeFor(id)
      // Event numbers seen for another session say nothing about this one.
      focused = { id, since, seq: null, settling: 'none', anchor: since, caughtUp: false }
      catchingUp.set(store.working().gap === 'loading')
      sendFocus()
      return store
    },
    addEntries(id, entries) {
      const s = storeFor(id)
      update(s, addEntries(s.working(), entries))
    },
    reloadSession(id) {
      reloadGap(id, gapFrom.get(id))
    },
    onCatchUp(fn) {
      catchUpFns.add(fn)
      return () => void catchUpFns.delete(fn)
    },
    onFrame: socket.onFrame,
    previews: () => previews,
    reconnectNow: socket.reconnectNow,
    close: socket.close,
  }
}

const PREVIEWS_KEY = 'seal.stream.previews'

function rememberedPreviews(ports: Ports): boolean {
  try { return ports.sharedStore.get(PREVIEWS_KEY) === '1' } catch { return false }
}

function rememberPreviews(ports: Ports, offered: boolean) {
  try { ports.sharedStore.set(PREVIEWS_KEY, offered ? '1' : '0') } catch { /* not kept; the next page asks after its hello */ }
}
