/**
 * The one connection to the gateway's live stream. It reconnects after a
 * drop with a growing delay up to a cap, gives up on a socket that doesn't
 * open within a deadline, and treats a socket that has been silent for too
 * long as dead (the server sends a heartbeat frame every 30 s; WebSocket
 * pings are invisible to page code). Everything goes through `Ports`.
 */

import { reportSignedOut } from '../auth/signedOut'
import type { Ports, SocketPort } from '../ports'
import { createStore, type Store } from '../store'
import { decodeFrame, type Frame } from '../wire/stream'
import { perf } from '../perf/perf'
import { backoffDelay, defaultBackoff, type BackoffOptions } from './backoff'

export type ConnState =
  | { s: 'connecting' }
  | { s: 'live' }
  /** `attempt` counts the failures since the last good frame. */
  | { s: 'reconnecting'; attempt: number; nextTryAt: number }
  | { s: 'closed' }

export type SocketOptions = {
  backoff: BackoffOptions
  connectDeadlineMs: number
  silenceMs: number
}

export const defaultSocketOptions: SocketOptions = {
  backoff: defaultBackoff,
  connectDeadlineMs: 30_000,
  silenceMs: 90_000,
}

export interface StreamSocket {
  state: Store<ConnState>
  /** Called with each usable frame. */
  onFrame(fn: (f: Frame) => void): () => void
  /** Called each time a socket opens, before any of its frames. */
  onOpen(fn: () => void): () => void
  /** Sends on the open socket; false when there is none. */
  send(text: string): boolean
  /** Tries again now instead of waiting out the delay. */
  reconnectNow(): void
  /** Closes for good. */
  close(): void
}

export function createStreamSocket(
  ports: Ports,
  url: string,
  options: Partial<SocketOptions> = {},
): StreamSocket {
  const opts = { ...defaultSocketOptions, ...options }
  const { clock } = ports
  const state = createStore<ConnState>({ s: 'connecting' })
  const frameFns = new Set<(f: Frame) => void>()
  const openFns = new Set<() => void>()
  let sock: SocketPort | null = null
  let isOpen = false
  let failures = 0
  let closed = false
  let lastHeardAt = 0
  let cancelTimer: (() => void) | null = null

  const setTimer = (ms: number, fn: () => void) => {
    cancelTimer?.()
    cancelTimer = clock.setTimer(ms, () => {
      cancelTimer = null
      fn()
    })
  }

  /** Abandons the current socket; its later events are ignored. */
  const drop = () => {
    const s = sock
    sock = null
    isOpen = false
    cancelTimer?.()
    cancelTimer = null
    if (s) {
      try {
        s.close()
      } catch {
        /* already closed */
      }
    }
  }

  const retryLater = () => {
    drop()
    if (closed) return
    const delay = backoffDelay(failures, opts.backoff)
    failures++
    state.set({ s: 'reconnecting', attempt: failures, nextTryAt: clock.now() + delay })
    setTimer(delay, connect)
  }

  // One timer watches for silence; it is moved only when it fires, not on
  // every message, so a fast stream doesn't churn timers.
  const watchSilence = () => {
    const quietFor = clock.now() - lastHeardAt
    if (quietFor >= opts.silenceMs) retryLater()
    else setTimer(opts.silenceMs - quietFor, watchSilence)
  }

  function connect() {
    if (closed) return
    drop()
    let s: SocketPort
    try {
      s = ports.openSocket(url)
    } catch {
      retryLater()
      return
    }
    sock = s
    setTimer(opts.connectDeadlineMs, retryLater)
    s.onOpen(() => {
      if (sock !== s) return
      isOpen = true
      lastHeardAt = clock.now()
      setTimer(opts.silenceMs, watchSilence)
      state.set({ s: 'live' })
      openFns.forEach((fn) => fn())
    })
    s.onMessage((text) => {
      if (sock !== s) return
      lastHeardAt = clock.now()
      const decoded = perf.begin('stream.decode')
      const frame = decodeFrame(text)
      decoded()
      if (frame === null) return
      // A good frame, not just an open socket, proves the server is healthy.
      failures = 0
      const handled = perf.enabled() ? perf.begin(`stream.${frame.type}`) : null
      frameFns.forEach((fn) => fn(frame))
      handled?.()
    })
    s.onClose(() => {
      if (sock !== s) return
      // Closed before it opened: the gateway may have refused this browser's sign-in.
      if (!isOpen) reportSignedOut()
      retryLater()
    })
  }

  connect()

  return {
    state,
    onFrame(fn) {
      frameFns.add(fn)
      return () => void frameFns.delete(fn)
    },
    onOpen(fn) {
      openFns.add(fn)
      return () => void openFns.delete(fn)
    },
    send(text) {
      if (!sock || !isOpen) return false
      try {
        sock.send(text)
        return true
      } catch {
        return false
      }
    },
    reconnectNow() {
      if (closed) return
      state.set({ s: 'connecting' })
      connect()
    },
    close() {
      closed = true
      drop()
      state.set({ s: 'closed' })
    },
  }
}
