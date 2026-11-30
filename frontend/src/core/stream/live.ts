/**
 * Keeps sessions live from the gateway's stream.
 *
 *   const live = createLiveConnection(ports, url)
 *   live.state                      Store<ConnState>: connecting / live / reconnecting / closed
 *   const s = live.openSession(id)  Store<SessionStream>; streams this session from now on
 *   live.addEntries(id, entries)    merge entries loaded over HTTP (duplicates are skipped)
 *   live.onFrame(fn)                every usable frame (lists, activity, changes...) for other parts
 *   live.reconnectNow(); live.close()
 *
 * Only one session streams at a time: `openSession` moves the focus. On each
 * (re)connect the focus is sent again with the newest finished entry's id,
 * so the server replays what was missed. Session stores publish at most once
 * per drawn frame, however many frames arrive.
 */

import type { Ports } from '../ports'
import { createFrameStore, type Store, type WritableStore } from '../store'
import { createStreamSocket, type ConnState, type SocketOptions } from '../connection/socket'
import { focusMessage, type Frame } from '../wire/stream'
import type { WireEntry } from '../wire/entry'
import { addEntries, emptySession, lastEntryId, reduce, type SessionStream } from './reduce'

export interface LiveConnection {
  state: Store<ConnState>
  /** Streams `sessionId`; `since` is the newest entry the caller already has. */
  openSession(sessionId: string, since?: string): Store<SessionStream>
  addEntries(sessionId: string, entries: readonly WireEntry[]): void
  onFrame(fn: (f: Frame) => void): () => void
  reconnectNow(): void
  close(): void
}

export function createLiveConnection(
  ports: Ports,
  url: string,
  options: Partial<SocketOptions> = {},
): LiveConnection {
  const socket = createStreamSocket(ports, url, options)
  const sessions = new Map<string, WritableStore<SessionStream> & { working(): SessionStream }>()
  let focused: { id: string; since: string | undefined } | null = null

  const storeFor = (id: string) => {
    let s = sessions.get(id)
    if (!s) {
      s = createFrameStore(emptySession(id), ports.frames)
      sessions.set(id, s)
    }
    return s
  }

  const sendFocus = () => {
    if (!focused) return
    const since = lastEntryId(storeFor(focused.id).working()) ?? focused.since
    socket.send(focusMessage(focused.id, since))
  }

  socket.onOpen(sendFocus)
  socket.onFrame((f) => {
    if ('sessionId' in f) {
      const s = sessions.get(f.sessionId)
      if (s) {
        const next = reduce(s.working(), f)
        if (next !== s.working()) s.set(next)
      }
    }
  })

  return {
    state: socket.state,
    openSession(id, since) {
      const store = storeFor(id)
      focused = { id, since }
      sendFocus()
      return store
    },
    addEntries(id, entries) {
      const s = storeFor(id)
      const next = addEntries(s.working(), entries)
      if (next !== s.working()) s.set(next)
    },
    onFrame: socket.onFrame,
    reconnectNow: socket.reconnectNow,
    close: socket.close,
  }
}
