/**
 * Collects the lines the connection reports and sends them as one request.
 *
 * A failed reconnect reports three things at once — that the socket closed,
 * how long until it is tried again, and that the next attempt has begun.
 * Sending each of those as its own request made a page facing a stopped
 * server post three times per cycle for what is a single event, so the
 * lines are joined and one request goes out per window.
 *
 * The window is short: a line reaches the log within a frame or two of the
 * thing it describes, which is as good as at once for someone reading it
 * afterwards, and the log holds one line per burst instead of three.
 *
 * The page sends through `send`; only `ui/platform` makes a real request.
 */

/** How long lines are gathered before the window's line is sent. */
export const LOG_WINDOW_MS = 250

export type LogLevel = 'debug' | 'info' | 'warn'

/** Where a joined line goes; a throw is the page's to swallow. */
export type LogSend = (level: LogLevel, msg: string) => void

export interface LogSink {
  log(level: LogLevel, msg: string): void
  /** Sends what is waiting now, rather than at the end of the window. */
  flush(): void
  /** Forgets what is waiting and takes no more lines. */
  dispose(): void
}

const severity: Record<LogLevel, number> = { debug: 0, info: 1, warn: 2 }

export function createLogSink(options: {
  clock: { setTimer(ms: number, fn: () => void): () => void }
  send: LogSend
}): LogSink {
  let lines: string[] = []
  let worst: LogLevel = 'debug'
  let cancel: (() => void) | null = null
  let disposed = false

  const sendNow = () => {
    cancel?.()
    cancel = null
    if (lines.length === 0) return
    const msg = lines.join(' | ')
    const level = worst
    lines = []
    worst = 'debug'
    try {
      options.send(level, msg)
    } catch {
      // Logging never breaks the page, and one failed send loses only its own window.
    }
  }

  return {
    log(level, msg) {
      if (disposed) return
      lines.push(msg)
      if (severity[level] > severity[worst]) worst = level
      cancel ??= options.clock.setTimer(LOG_WINDOW_MS, sendNow)
    },
    flush: sendNow,
    dispose() {
      disposed = true
      cancel?.()
      cancel = null
      lines = []
      worst = 'debug'
    },
  }
}
