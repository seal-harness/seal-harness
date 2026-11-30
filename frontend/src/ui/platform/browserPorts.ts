import type { KeyValuePort, Ports, SocketPort } from '../../core/ports'

function storage(get: () => Storage): KeyValuePort {
  return {
    get: (k) => { try { return get().getItem(k) } catch { return null } },
    set: (k, v) => get().setItem(k, v),
    remove: (k) => { try { get().removeItem(k) } catch { /* nothing to remove */ } },
  }
}

function socket(url: string): SocketPort {
  const ws = new WebSocket(url)
  return {
    send: (d) => ws.send(d),
    close: () => ws.close(),
    onOpen: (fn) => ws.addEventListener('open', () => fn()),
    onMessage: (fn) => ws.addEventListener('message', (e) => typeof e.data === 'string' && fn(e.data)),
    onClose: (fn) => ws.addEventListener('close', () => fn()),
  }
}

/** The real browser behind the core's ports. */
export const browserPorts: Ports = {
  clock: {
    now: () => Date.now(),
    setTimer: (ms, fn) => { const t = setTimeout(fn, ms); return () => clearTimeout(t) },
  },
  frames: { request: (fn) => { const r = requestAnimationFrame(() => fn()); return () => cancelAnimationFrame(r) } },
  async http(req) {
    const res = await fetch(req.path, {
      method: req.method,
      signal: req.signal,
      credentials: 'same-origin',
      headers: { ...(req.body === undefined ? {} : { 'content-type': 'application/json' }), ...req.headers },
      body: req.body === undefined ? undefined : JSON.stringify(req.body),
    })
    const text = await res.text()
    let body: unknown = null
    try { body = text ? JSON.parse(text) : null } catch { body = text }
    return { status: res.status, body }
  },
  openSocket: socket,
  tabStore: storage(() => sessionStorage),
  sharedStore: storage(() => localStorage),
}
