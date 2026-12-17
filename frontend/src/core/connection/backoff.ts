/** How long to wait before reconnect attempt `attempt` (0 for the first). */

export type BackoffOptions = { baseMs: number; capMs: number }

/**
 * The stream's reconnect delay: half a second for the first try, doubling to
 * 15 s. A stopped server is picked up again quickly, and one left down
 * overnight is asked about every 15 s rather than every 5.
 */
export const defaultBackoff: BackoffOptions = { baseMs: 500, capMs: 15_000 }

export function backoffDelay(attempt: number, { baseMs, capMs }: BackoffOptions = defaultBackoff): number {
  // The exponent stops growing well past the cap, so a long outage can't overflow it.
  return Math.min(baseMs * 2 ** Math.min(Math.max(attempt, 0), 20), capMs)
}
