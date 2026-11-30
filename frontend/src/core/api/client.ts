import { DecodeError, type Decoder } from '../decode'
import type { HttpRequest, Ports } from '../ports'

/**
 * Why a request didn't give a value:
 * - `signed-out`: the gateway wants a new sign-in.
 * - `refused`: the gateway answered and said no (4xx).
 * - `failed`: the gateway failed, or its answer was damaged.
 * - `unknown`: no answer in time; the request may or may not have happened.
 */
export type ApiError = { kind: 'signed-out' | 'refused' | 'failed' | 'unknown'; status?: number; message: string }

export type Result<T> = { ok: true; value: T } | { ok: false; error: ApiError }

export const DEFAULT_DEADLINE_MS = 15_000

function messageOf(body: unknown, fallback: string): string {
  const m = (body as { error?: unknown } | null)?.error
  return typeof m === 'string' ? m : fallback
}

export async function request<T>(
  ports: Ports,
  req: Omit<HttpRequest, 'signal'>,
  decode: Decoder<T>,
  deadlineMs = DEFAULT_DEADLINE_MS,
): Promise<Result<T>> {
  const abort = new AbortController()
  let timedOut = false
  const cancel = ports.clock.setTimer(deadlineMs, () => { timedOut = true; abort.abort() })
  try {
    const res = await ports.http({ ...req, signal: abort.signal })
    if (res.status === 401) return { ok: false, error: { kind: 'signed-out', status: 401, message: 'Sign in again.' } }
    if (res.status >= 400 && res.status < 500) {
      return { ok: false, error: { kind: 'refused', status: res.status, message: messageOf(res.body, 'Seal refused the request.') } }
    }
    if (res.status >= 500) {
      return { ok: false, error: { kind: 'failed', status: res.status, message: messageOf(res.body, 'Seal failed to answer.') } }
    }
    return { ok: true, value: decode(res.body) }
  } catch (e) {
    if (e instanceof DecodeError) return { ok: false, error: { kind: 'failed', message: "Seal's answer couldn't be read." } }
    return { ok: false, error: { kind: 'unknown', message: timedOut ? 'No answer in time.' : 'Seal could not be reached.' } }
  } finally {
    cancel()
  }
}
