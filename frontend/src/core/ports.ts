/**
 * Everything the core needs from outside. The core never touches the
 * browser directly; the app passes real ports in, tests pass fakes.
 */

export type HttpRequest = {
  method: 'GET' | 'POST' | 'PUT' | 'DELETE'
  path: string
  body?: unknown
  /** Extra request headers, e.g. a passkey enrolment token. */
  headers?: Record<string, string>
  signal?: AbortSignal
}

export type HttpResponse = { status: number; body: unknown }

/** An answer read as bytes; header names are lower case. */
export type FileResponse = { status: number; headers: Record<string, string>; bytes: Blob }

export interface SocketPort {
  send(data: string): void
  close(): void
  onOpen(fn: () => void): void
  onMessage(fn: (data: string) => void): void
  onClose(fn: () => void): void
}

export interface KeyValuePort {
  get(key: string): string | null
  /** Throws when the value can't be stored. */
  set(key: string, value: string): void
  remove(key: string): void
}

export interface Ports {
  clock: {
    now(): number
    /** Calls `fn` once after `ms`; the returned function cancels it. */
    setTimer(ms: number, fn: () => void): () => void
  }
  /** Calls `fn` before the next drawn frame; the returned function cancels it. */
  frames: { request(fn: () => void): () => void }
  http(req: HttpRequest): Promise<HttpResponse>
  /** Like `http`, for a route that answers with a file's bytes instead of JSON. */
  httpFile(req: HttpRequest): Promise<FileResponse>
  openSocket(url: string): SocketPort
  /** This tab only (drafts, positions). */
  tabStore: KeyValuePort
  /** Every tab of this browser, kept across restarts (what was last seen). */
  sharedStore: KeyValuePort
}
