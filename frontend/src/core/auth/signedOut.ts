/**
 * A hint that this browser may no longer be signed in: a request answered
 * 401, or the live stream was refused before it opened. The access gate
 * listens and checks sign-in once; nothing here checks on a timer.
 */
const listeners = new Set<() => void>()

export function reportSignedOut(): void {
  for (const fn of [...listeners]) fn()
}

/** Calls `fn` on each hint; the returned function stops listening. */
export function onSignedOut(fn: () => void): () => void {
  listeners.add(fn)
  return () => void listeners.delete(fn)
}
