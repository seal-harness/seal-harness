/** How long to wait before reconnect attempt `attempt` (0 for the first). */

export type BackoffOptions = { baseMs: number; capMs: number }

export const defaultBackoff: BackoffOptions = { baseMs: 250, capMs: 5000 }

export function backoffDelay(attempt: number, { baseMs, capMs }: BackoffOptions = defaultBackoff): number {
  // The exponent stops growing well past the cap, so a long outage can't overflow it.
  return Math.min(baseMs * 2 ** Math.min(Math.max(attempt, 0), 20), capMs)
}
