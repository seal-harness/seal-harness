import type { HttpRequest, HttpResponse, KeyValuePort, Ports, SharedKeyValuePort, SocketPort, UploadRequest } from '../../core/ports'

function storage(get: () => Storage): KeyValuePort {
  return {
    get: (k) => { try { return get().getItem(k) } catch { return null } },
    set: (k, v) => get().setItem(k, v),
    remove: (k) => { try { get().removeItem(k) } catch { /* nothing to remove */ } },
  }
}

/** localStorage, which every tab of this browser shares; the browser tells the other tabs of each change. */
function sharedStorage(): SharedKeyValuePort {
  return {
    ...storage(() => localStorage),
    onChange(fn) {
      const heard = (e: StorageEvent) => {
        try { if (e.storageArea === localStorage) fn(e.key) } catch { /* no storage: nothing changes */ }
      }
      window.addEventListener('storage', heard)
      return () => window.removeEventListener('storage', heard)
    },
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

function requestInit(req: HttpRequest): RequestInit {
  return {
    method: req.method,
    signal: req.signal,
    credentials: 'same-origin',
    headers: { ...(req.body === undefined ? {} : { 'content-type': 'application/json' }), ...req.headers },
    body: req.body === undefined ? undefined : JSON.stringify(req.body),
  }
}

function parsed(text: string): unknown {
  try { return text ? JSON.parse(text) : null } catch { return text }
}

/** A POST of raw bytes. XMLHttpRequest, because only it reports how much of a body has gone out. */
function upload(req: UploadRequest): Promise<HttpResponse> {
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest()
    xhr.open('POST', req.path)
    xhr.withCredentials = true
    xhr.setRequestHeader('content-type', req.contentType)
    xhr.upload.addEventListener('progress', (e) => { if (e.lengthComputable) req.onProgress?.(e.loaded, e.total) })
    xhr.addEventListener('load', () => resolve({ status: xhr.status, body: parsed(xhr.responseText) }))
    xhr.addEventListener('error', () => reject(new TypeError('network')))
    xhr.addEventListener('abort', () => reject(new DOMException('aborted', 'AbortError')))
    if (req.signal?.aborted) { reject(new DOMException('aborted', 'AbortError')); return }
    req.signal?.addEventListener('abort', () => xhr.abort())
    xhr.send(req.bytes)
  })
}

/** 128 random bits as hex; works without a secure context, unlike randomUUID. */
function randomId(): string {
  const b = new Uint8Array(16)
  crypto.getRandomValues(b)
  return Array.from(b, (x) => x.toString(16).padStart(2, '0')).join('')
}

/** Hands bytes to the browser as a saved file named `name`. */
export function saveBytes(name: string, bytes: Blob): void {
  const url = URL.createObjectURL(bytes)
  const a = document.createElement('a')
  a.href = url
  a.download = name
  document.body.appendChild(a)
  a.click()
  a.remove()
  // The browser has taken the file by now; the address is only memory.
  setTimeout(() => URL.revokeObjectURL(url), 10_000)
}

/** The real browser behind the core's ports. */
export const browserPorts: Ports = {
  clock: {
    now: () => Date.now(),
    precise: () => performance.now(),
    setTimer: (ms, fn) => { const t = setTimeout(fn, ms); return () => clearTimeout(t) },
  },
  frames: { request: (fn) => { const r = requestAnimationFrame(() => fn()); return () => cancelAnimationFrame(r) } },
  async http(req) {
    const res = await fetch(req.path, requestInit(req))
    const timing = res.headers.get('server-timing')
    const more = res.headers.get('x-has-more')
    return {
      status: res.status,
      body: parsed(await res.text()),
      ...(timing ? { timing } : {}),
      ...(more === 'true' || more === 'false' ? { hasMore: more === 'true' } : {}),
    }
  },
  async httpFile(req) {
    const res = await fetch(req.path, requestInit(req))
    const headers: Record<string, string> = {}
    res.headers.forEach((value, name) => { headers[name.toLowerCase()] = value })
    return { status: res.status, headers, bytes: await res.blob() }
  },
  upload,
  ids: { next: randomId },
  log(level, msg) {
    // Fire-and-forget: the browser's line is written by the gateway, so a
    // developer reading seal.log sees both sides of a connection in order.
    try {
      void fetch('/api/client-log', {
        method: 'POST',
        credentials: 'same-origin',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ level, msg }),
        keepalive: true,
      }).catch(() => undefined)
    } catch {
      // Logging never breaks the page.
    }
  },
  openSocket: socket,
  tabStore: storage(() => sessionStorage),
  sharedStore: sharedStorage(),
}
