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
import { createLogSink, type LogLevel, type LogSink } from './log'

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
  /**
   * Where this page's lines go, joined into one request per window. The page
   * makes the request. A caller that also reports lines of its own (the live
   * connection does) passes the same sink, so one window is one request.
   */
  sink: LogSink | null = null,
): StreamSocket {
  const opts = { ...defaultSocketOptions, ...options }
  const { clock } = ports
  const lines = sink ?? (ports.log === undefined ? null : createLogSink({ clock, send: (level, msg) => ports.log?.(level, msg) }))
  const state = createStore<ConnState>({ s: 'connecting' })
  const frameFns = new Set<(f: Frame) => void>()
  const openFns = new Set<() => void>()
  // One id for this page's socket, so its reconnects read as one client in
  // the gateway log (the server's connection id changes every reconnect).
  const clientId = ports.ids.next()
  const say = (level: LogLevel, msg: string) => {
    lines?.log(level, `[web:${clientId}] ${msg}`)
  }
  let sock: SocketPort | null = null
  let isOpen = false
  let failures = 0
  let closed = false
  let lastHeardAt = 0
  let openedAt = 0
  let connectStartedAt = 0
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

  const retryLater = (reason: string) => {
    const wasOpen = isOpen
    const lived = wasOpen ? clock.now() - openedAt : 0
    drop()
    if (closed) return
    const delay = backoffDelay(failures, opts.backoff)
    failures++
    // One line for the whole failed attempt: what ended, how long it lasted,
    // which try this was, and when the next one starts.
    say('warn', `attempt ${failures} failed after ${lived}ms (${reason}); retrying in ${delay}ms`)
    state.set({ s: 'reconnecting', attempt: failures, nextTryAt: clock.now() + delay })
    setTimer(delay, connect)
  }

  // One timer watches for silence; it is moved only when it fires, not on
  // every message, so a fast stream doesn't churn timers.
  const watchSilence = () => {
    const quietFor = clock.now() - lastHeardAt
    if (quietFor >= opts.silenceMs) retryLater(`silent ${quietFor}ms`)
    else setTimer(opts.silenceMs - quietFor, watchSilence)
  }

  function connect() {
    if (closed) return
    drop()
    openedAt = 0
    connectStartedAt = clock.now()
    let s: SocketPort
    try {
      s = ports.openSocket(url)
    } catch (e) {
      say('warn', `openSocket threw: ${String(e)}`)
      retryLater('openSocket threw')
      return
    }
    sock = s
    setTimer(opts.connectDeadlineMs, () => retryLater('connect deadline'))
    s.onOpen(() => {
      if (sock !== s) return
      isOpen = true
      openedAt = clock.now()
      lastHeardAt = clock.now()
      setTimer(opts.silenceMs, watchSilence)
      say('info', `open after ${openedAt - connectStartedAt}ms`)
      state.set({ s: 'live' })
      openFns.forEach((fn) => fn())
    })
    s.onMessage((text) => {
      if (sock !== s) return
      lastHeardAt = clock.now()
      const decoded = perf.begin('stream.decode')
      const frame = decodeFrame(text)
      decoded()
      if (frame === null) {
        say('warn', `undecodable frame bytes=${text.length}`)
        return
      }
      // A good frame, not just an open socket, proves the server is healthy.
      const wasFailures = failures
      failures = 0
      if (wasFailures > 0) say('info', `frame ${frame.type} reset failures (was ${wasFailures})`)
      // Control frames are what a stuck connection is missing; entry frames
      // stream constantly, so only their absence is interesting.
      if (frame.type === 'hello' || frame.type === 'lists' || frame.type === 'sync' || frame.type === 'replay-end') {
        say('info', `frame ${frame.type} bytes=${text.length}`)
      } else if (frame.type !== 'entry' && frame.type !== 'entry-update'
        && frame.type !== 'heartbeat' && frame.type !== 'lists-status') {
        say('debug', `frame ${frame.type} bytes=${text.length}`)
      }
      const handled = perf.enabled() ? perf.begin(`stream.${frame.type}`) : null
      frameFns.forEach((fn) => fn(frame))
      handled?.()
    })
    s.onClose(() => {
      if (sock !== s) return
      // Closed before it opened: the gateway may have refused this browser's sign-in.
      if (!isOpen) reportSignedOut()
      retryLater('closed')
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
      say('info', 'reconnect requested by the page')
      state.set({ s: 'connecting' })
      connect()
    },
    close() {
      say('info', 'closed by the page')
      // The page is going away: send the window's line now rather than
      // leaving it for a timer that will never fire.
      lines?.flush()
      closed = true
      drop()
      state.set({ s: 'closed' })
    },
  }
}
