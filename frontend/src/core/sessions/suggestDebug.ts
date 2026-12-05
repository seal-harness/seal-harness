import type { KeyValuePort } from '../ports'

/**
 * A trace for the new-session suggestion path, off unless asked for.
 *
 * The feature's whole design is to say nothing when it cannot propose: no
 * spinner, no placeholder churn, no dialog. That is right for people, and
 * useless for diagnosis — every failure looks identical to "the message was
 * too short" or "nothing cleared the threshold". This gives the path a voice
 * when someone asks for one.
 *
 * Turn it on from the browser console and reload:
 *
 *   localStorage.setItem('seal.suggest.debug', '1')
 *
 * Turn it off with `localStorage.removeItem('seal.suggest.debug')`.
 *
 * It reports only what the page already holds — the flag, the word count, the
 * open fields, and the answer's own reason words. It never logs the message
 * text, a repository URL, or anything from the vault.
 */

/** The setting this trace follows. Named like `seal.perf`, for the same reason. */
export const SUGGEST_DEBUG_KEY = 'seal.suggest.debug'

let enabled = false

/**
 * Read the switch from the same tab store the rest of the app uses. `core/` may
 * reach browser storage only through a port, so this takes the store rather than
 * touching `localStorage` itself.
 */
export function readSuggestDebug(tabStore: KeyValuePort): boolean {
  try {
    enabled = tabStore.get(SUGGEST_DEBUG_KEY) === '1'
  } catch {
    // A store that throws should not break a page that otherwise works; a
    // missing trace is not worth an exception.
    enabled = false
  }
  return enabled
}

export function suggestDebugOn(): boolean {
  return enabled
}

/** One trace line. `detail` is flat scalars, never the message text. */
export function suggestDebug(step: string, detail?: Record<string, string | number | boolean | undefined>): void {
  if (!enabled) return
  const parts = Object.entries(detail ?? {})
    .filter(([, v]) => v !== undefined)
    .map(([k, v]) => `${k}=${String(v)}`)
  // eslint-disable-next-line no-console
  console.debug(`[suggest] ${step}${parts.length > 0 ? ` ${parts.join(' ')}` : ''}`)
}
