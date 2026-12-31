/**
 * Fake ports for core tests: a clock moved by hand, frames flushed by hand,
 * sockets the test drives as the server, and a record of HTTP requests.
 */

import type { HttpRequest, HttpResponse, KeyValuePort, Ports, SharedKeyValuePort, SocketPort, UploadRequest } from '../ports'

export class FakeSocket implements SocketPort {
  sent: string[] = []
  closed = false
  private openFns: (() => void)[] = []
  private messageFns: ((d: string) => void)[] = []
  private closeFns: (() => void)[] = []
  constructor(readonly url: string) {}
  send(data: string) {
    if (this.closed) throw new Error('send on a closed socket')
    this.sent.push(data)
  }
  close() {
    this.closed = true
  }
  onOpen(fn: () => void) {
    this.openFns.push(fn)
  }
  onMessage(fn: (d: string) => void) {
    this.messageFns.push(fn)
  }
  onClose(fn: () => void) {
    this.closeFns.push(fn)
  }
  // Server side.
  open() {
    this.openFns.forEach((f) => f())
  }
  push(frame: unknown) {
    const text = typeof frame === 'string' ? frame : JSON.stringify(frame)
    this.messageFns.forEach((f) => f(text))
  }
  drop() {
    this.closed = true
    this.closeFns.forEach((f) => f())
  }
}

export function createFakePorts() {
  let now = 0
  let nextId = 0
  const timers = new Map<number, { at: number; fn: () => void }>()
  let frameQueue: (() => void)[] = []
  const sockets: FakeSocket[] = []
  const requests: HttpRequest[] = []
  const uploads: UploadRequest[] = []
  const logs: { level: 'debug' | 'info' | 'warn'; msg: string }[] = []
  let idCount = 0
  // Answers every upload; tests replace it to play the gateway.
  let answerUpload: (req: UploadRequest) => HttpResponse | Promise<HttpResponse> = () => ({ status: 200, body: null })
  // Answers every request; tests replace it to play the gateway.
  let answer: (req: HttpRequest) => HttpResponse | Promise<HttpResponse> = () => ({ status: 200, body: null })
  const memory = (m = new Map<string, string>()): KeyValuePort =>
    ({ get: (k) => m.get(k) ?? null, set: (k, v) => void m.set(k, v), remove: (k) => void m.delete(k) })
  // The maps are named too, so a test can ask what was written without reaching
  // into another tab of the same browser.
  const tab = new Map<string, string>()
  const tabStore = memory(tab)
  const shared = new Map<string, string>()
  const otherTabs = new Set<(key: string | null) => void>()
  const sharedStore: SharedKeyValuePort = {
    ...memory(shared),
    onChange(fn) {
      otherTabs.add(fn)
      return () => void otherTabs.delete(fn)
    },
  }
  /** Another tab of this browser sets `key` (null value: removes it; null key: clears them all). */
  const changeElsewhere = (key: string | null, value: string | null) => {
    if (key === null) shared.clear()
    else if (value === null) shared.delete(key)
    else shared.set(key, value)
    otherTabs.forEach((fn) => fn(key))
  }
  const ports: Ports = {
    clock: {
      now: () => now,
      setTimer(ms, fn) {
        const id = nextId++
        timers.set(id, { at: now + Math.max(0, ms), fn })
        return () => void timers.delete(id)
      },
    },
    frames: {
      request(fn) {
        frameQueue.push(fn)
        return () => {
          frameQueue = frameQueue.filter((f) => f !== fn)
        }
      },
    },
    http(req) {
      requests.push(req)
      return Promise.resolve(answer(req))
    },
    httpFile(req) {
      requests.push(req)
      return Promise.resolve({ status: 200, headers: {}, bytes: new Blob([]) })
    },
    upload(req) {
      uploads.push(req)
      return Promise.resolve().then(() => answerUpload(req))
    },
    ids: { next: () => `id-${++idCount}` },
    log(level, msg) {
      logs.push({ level, msg })
    },
    openSocket(url) {
      const s = new FakeSocket(url)
      sockets.push(s)
      return s
    },
    tabStore,
    sharedStore,
  }
  /** Moves time forward, running each timer that falls due, in order. */
  const advance = (ms: number) => {
    const end = now + ms
    for (;;) {
      let due: [number, { at: number; fn: () => void }] | undefined
      for (const t of timers) if (t[1].at <= end && (!due || t[1].at < due[1].at)) due = t
      if (!due) break
      timers.delete(due[0])
      now = due[1].at
      due[1].fn()
    }
    now = end
  }
  const flushFrames = () => {
    const q = frameQueue
    frameQueue = []
    q.forEach((f) => f())
  }
  const lastSocket = () => {
    const s = sockets[sockets.length - 1]
    if (!s) throw new Error('no socket opened')
    return s
  }
  const answerHttp = (fn: typeof answer) => {
    answer = fn
  }
  const answerUploads = (fn: typeof answerUpload) => {
    answerUpload = fn
  }
  return {
    ports, changeElsewhere, advance, flushFrames, sockets, lastSocket, requests, logs, answerHttp, uploads, answerUploads,
    pendingFrames: () => frameQueue.length,
    // What a recorder test needs to see: timers left armed, and anything written
    // to either store. None of these expose a value a page could read.
    pendingTimers: () => timers.size,
    tabEntries: () => Array.from(tab.entries()),
    sharedEntries: () => Array.from(shared.entries()),
  }
}
