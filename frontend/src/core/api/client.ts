import { DecodeError, type Decoder } from '../decode'
import { reportSignedOut } from '../auth/signedOut'
import type { HttpRequest, HttpResponse, Ports, UploadRequest } from '../ports'
import { perf, routeName } from '../perf/perf'

/**
 * Why a request didn't give a value:
 * - `signed-out`: the gateway wants a new sign-in.
 * - `refused`: the gateway answered and said no (4xx).
 * - `failed`: the gateway failed, or its answer was damaged.
 * - `unknown`: no answer in time; the request may or may not have happened.
 */
export type ApiError = {
  kind: 'signed-out' | 'refused' | 'failed' | 'unknown'
  status?: number
  message: string
  /** The gateway's machine-readable reason, when it sent one. */
  code?: string
  /** The gateway's suggested next step, when it sent one. */
  hint?: string
  /** A fixed word for why, on routes that send one (attachments). */
  reason?: string
  /** A fixed word for a state, on routes that send one (a key save with no vault open). */
  state?: string
  /** More about the refusal, e.g. the item as it is stored now after a stale save. */
  details?: unknown
}

/** The vault is locked, so a stored secret couldn't be read or written. */
export const isVaultLocked = (e: ApiError): boolean => e.code === 'vault_locked'

/** Seal can't read its settings file, so nothing was shown or changed. */
export const isSettingsUnreadable = (e: ApiError): boolean => e.code === 'settings_unreadable'

/** The item was changed since it was read, so the save was refused; `details` holds it as stored now. */
export const isStaleVersion = (e: ApiError): boolean => e.code === 'stale_version'

export type Result<T> = { ok: true; value: T } | { ok: false; error: ApiError }

export const DEFAULT_DEADLINE_MS = 15_000

function refusal(kind: ApiError['kind'], status: number, body: unknown, fallback: string): ApiError {
  const b = (typeof body === 'object' && body !== null ? body : {}) as { error?: unknown; code?: unknown; hint?: unknown; reason?: unknown; state?: unknown; details?: unknown }
  return {
    kind,
    status,
    message: typeof b.error === 'string' ? b.error : fallback,
    ...(typeof b.code === 'string' ? { code: b.code } : {}),
    ...(typeof b.hint === 'string' ? { hint: b.hint } : {}),
    ...(typeof b.reason === 'string' ? { reason: b.reason } : {}),
    ...(typeof b.state === 'string' ? { state: b.state } : {}),
    ...(b.details !== undefined ? { details: b.details } : {}),
  }
}

/** The error a status stands for, or null for a good answer. */
function failureFor(status: number, body: unknown): ApiError | null {
  if (status === 401) {
    reportSignedOut()
    return { kind: 'signed-out', status: 401, message: 'Sign in again.' }
  }
  if (status >= 400 && status < 500) return refusal('refused', status, body, 'Seal refused the request.')
  if (status >= 500) return refusal('failed', status, body, 'Seal failed to answer.')
  return null
}

/**
 * Ties a caller's signal to the one this request hands the transport, so aborting it
 * really stops the request in flight instead of only losing the answer on arrival.
 * The returned function undoes the tie, so a signal that outlives a request does not
 * collect one listener per request.
 */
function linkExternal(outer: AbortSignal | undefined, abort: AbortController): () => void {
  if (outer === undefined) return () => undefined
  // An aborted signal never fires again, so carry that over now: a caller who has
  // already given up sends nothing.
  if (outer.aborted) {
    abort.abort()
    return () => undefined
  }
  const onAbort = () => abort.abort()
  outer.addEventListener('abort', onAbort)
  return () => outer.removeEventListener('abort', onAbort)
}

/** What a request reads as when it was called off before it was ever sent. */
const cancelled = (): Result<never> =>
  ({ ok: false, error: { kind: 'unknown', message: 'Seal could not be reached.' } })

/**
 * Runs `send` with a deadline (none when null); a throw or a missed deadline reads as
 * no answer. `outer`, when given, cancels the request early: aborting it aborts the
 * transport's own signal, and a signal already aborted sends nothing at all.
 */
async function withDeadline<T>(
  ports: Ports,
  deadlineMs: number | null,
  send: (signal: AbortSignal) => Promise<Result<T>>,
  outer?: AbortSignal,
): Promise<Result<T>> {
  const abort = new AbortController()
  const unlink = linkExternal(outer, abort)
  if (abort.signal.aborted) { unlink(); return cancelled() }
  let timedOut = false
  const cancel = deadlineMs === null ? () => undefined : ports.clock.setTimer(deadlineMs, () => { timedOut = true; abort.abort() })
  try {
    return await send(abort.signal)
  } catch (e) {
    if (e instanceof DecodeError) return { ok: false, error: { kind: 'failed', message: "Seal's answer couldn't be read." } }
    return { ok: false, error: { kind: 'unknown', message: timedOut ? 'No answer in time.' : 'Seal could not be reached.' } }
  } finally {
    cancel()
    unlink()
  }
}

/**
 * Sends a request and reads its answer. `signal` cancels it early, which is how a
 * superseded ask is really cancelled rather than merely ignored.
 */
export function request<T>(
  ports: Ports,
  req: Omit<HttpRequest, 'signal'>,
  decode: Decoder<T>,
  deadlineMs: number | null = DEFAULT_DEADLINE_MS,
  signal?: AbortSignal,
): Promise<Result<T>> {
  return requestAnswer(ports, req, (body) => decode(body), deadlineMs, signal)
}

/** `request` whose decoder also sees the answer's headers. */
export async function requestAnswer<T>(
  ports: Ports,
  req: Omit<HttpRequest, 'signal'>,
  decode: (body: unknown, res: HttpResponse) => T,
  deadlineMs: number | null = DEFAULT_DEADLINE_MS,
  signal?: AbortSignal,
): Promise<Result<T>> {
  const route = perf.enabled() ? routeName(req.method, req.path) : null
  const done = route === null ? null : perf.begin(`server.${route}`)
  return withDeadline(ports, deadlineMs, async (inner) => {
    const res = await ports.http({ ...req, signal: inner })
    if (done !== null && route !== null) {
      done(Array.isArray(res.body) ? res.body.length : undefined, { status: res.status })
      perf.recordServerTiming(res.timing, route)
    }
    const failure = failureFor(res.status, res.body)
    return failure ? { ok: false, error: failure } : { ok: true, value: decode(res.body, res) }
  }, signal)
}

export type FileAnswer = { bytes: Blob; headers: Record<string, string> }

/** Files can be large, so their deadline is longer. */
export const FILE_DEADLINE_MS = 120_000

/** A request whose good answer is a file's bytes; a refusal's body is still read for its reason. */
export async function requestFile(
  ports: Ports,
  req: Omit<HttpRequest, 'signal'>,
  deadlineMs = FILE_DEADLINE_MS,
): Promise<Result<FileAnswer>> {
  return withDeadline(ports, deadlineMs, async (signal) => {
    const res = await ports.httpFile({ ...req, signal })
    if (res.status < 400) return { ok: true, value: { bytes: res.bytes, headers: res.headers } }
    let body: unknown = null
    try { body = JSON.parse(await res.bytes.text()) } catch { /* not JSON */ }
    return { ok: false, error: failureFor(res.status, body) ?? refusal('failed', res.status, body, 'Seal failed to answer.') }
  })
}

/** Sends a file's bytes as the body; the answer is JSON, as with `request`. */
export async function requestUpload<T>(
  ports: Ports,
  req: Omit<UploadRequest, 'signal'>,
  decode: Decoder<T>,
  deadlineMs = FILE_DEADLINE_MS,
): Promise<Result<T>> {
  return withDeadline(ports, deadlineMs, async (signal) => {
    const res = await ports.upload({ ...req, signal })
    const failure = failureFor(res.status, res.body)
    return failure ? { ok: false, error: failure } : { ok: true, value: decode(res.body) }
  })
}
