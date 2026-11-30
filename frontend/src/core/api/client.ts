import { DecodeError, type Decoder } from '../decode'
import type { HttpRequest, Ports } from '../ports'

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
}

export type Result<T> = { ok: true; value: T } | { ok: false; error: ApiError }

export const DEFAULT_DEADLINE_MS = 15_000

function refusal(kind: ApiError['kind'], status: number, body: unknown, fallback: string): ApiError {
  const b = (typeof body === 'object' && body !== null ? body : {}) as { error?: unknown; code?: unknown; hint?: unknown }
  return {
    kind,
    status,
    message: typeof b.error === 'string' ? b.error : fallback,
    ...(typeof b.code === 'string' ? { code: b.code } : {}),
    ...(typeof b.hint === 'string' ? { hint: b.hint } : {}),
  }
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
      return { ok: false, error: refusal('refused', res.status, res.body, 'Seal refused the request.') }
    }
    if (res.status >= 500) {
      return { ok: false, error: refusal('failed', res.status, res.body, 'Seal failed to answer.') }
    }
    return { ok: true, value: decode(res.body) }
  } catch (e) {
    if (e instanceof DecodeError) return { ok: false, error: { kind: 'failed', message: "Seal's answer couldn't be read." } }
    return { ok: false, error: { kind: 'unknown', message: timedOut ? 'No answer in time.' : 'Seal could not be reached.' } }
  } finally {
    cancel()
  }
}
