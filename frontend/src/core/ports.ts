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

/**
 * `timing`: the answer's `Server-Timing` header, when it sent one.
 * `hasMore`: its `X-Has-More` header, when it sent one: whether a page of a
 * list left out earlier items.
 */
export type HttpResponse = { status: number; body: unknown; timing?: string; hasMore?: boolean }

/** An answer read as bytes; header names are lower case. */
export type FileResponse = { status: number; headers: Record<string, string>; bytes: Blob }

/** Raw bytes sent as a request body, e.g. a file being attached. */
export type UploadRequest = {
  path: string
  bytes: Blob
  contentType: string
  signal?: AbortSignal
  /** Called as the bytes go out: how many have been sent of how many. */
  onProgress?(sent: number, total: number): void
}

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

/** A store every tab of this browser shares; it says when another tab changes it. */
export interface SharedKeyValuePort extends KeyValuePort {
  /** Calls `fn` with the key another tab changed, or null when it cleared them all; the returned function stops it. */
  onChange(fn: (key: string | null) => void): () => void
}

export interface Ports {
  clock: {
    now(): number
    /** A finer clock for timings, in milliseconds from an arbitrary start. */
    precise?(): number
    /** Calls `fn` once after `ms`; the returned function cancels it. */
    setTimer(ms: number, fn: () => void): () => void
  }
  /** Calls `fn` before the next drawn frame; the returned function cancels it. */
  frames: { request(fn: () => void): () => void }
  http(req: HttpRequest): Promise<HttpResponse>
  /** Like `http`, for a route that answers with a file's bytes instead of JSON. */
  httpFile(req: HttpRequest): Promise<FileResponse>
  /** Sends bytes as the body of a POST and reads the JSON answer, like `http`. */
  upload(req: UploadRequest): Promise<HttpResponse>
  /** A new random id, unique enough to name one request so a retry of it is recognised. */
  ids: { next(): string }
  /**
   * A line for the gateway's log, when there is one. Frontend-only trouble
   * (the socket reconnecting, a frame that never came) otherwise leaves no
   * trace on the server. Logging must never throw or block the page.
   */
  log?(level: 'debug' | 'info' | 'warn', msg: string): void
  openSocket(url: string): SocketPort
  /** This tab only (drafts, positions). */
  tabStore: KeyValuePort
  /** Every tab of this browser, kept across restarts (what was last seen). */
  sharedStore: SharedKeyValuePort
}
