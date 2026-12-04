import { askSuggest, type Guessable, type SuggestAnswer } from '../api/suggest'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import type { Cleared } from './suggest'

/**
 * The suggestion store: it decides *when* to ask (after the message settles, not
 * per keystroke) and *which* answer to believe (the newest), and it owns the
 * per-session `cleared` set. It does not merge a guess into the form — that needs
 * the page's effective values and the DOM, so the page does it (design §8.1).
 * Keeping `cleared` here means one place can answer "was this field taken back?",
 * and one place is where the "never written to tabStore" assertion points.
 */

/** How long a message must hold still before Seal asks. Five keystrokes inside
 *  this window make one call, not five — the frozen Cost sentence's claim. */
export const SUGGEST_DEBOUNCE_MS = 800

export type AskInput = {
  /** The message, exactly as typed. */
  message: string
  /** The fields the page will still accept a guess for. */
  open: readonly Guessable[]
  /** The repository the page already knows, which narrows model candidates. */
  known: { repo?: string }
}

export type SuggestionsStore = Store<SuggestAnswer> & {
  /**
   * Note that the message changed. Asks once it has settled; a newer message
   * supersedes a pending or in-flight ask, which is cancelled rather than
   * merely ignored.
   */
  ask(input: AskInput): void
  /** Forget everything: no pending ask, no in-flight one, no cleared fields. */
  reset(): void
  /** Record that a field's guess was taken back, so it is never filled again. */
  clear(g: Guessable): void
  /** Record that every guessed field was taken back (clear-all). */
  clearAll(gs: readonly Guessable[]): void
  /** Which fields were cleared this session. In memory only, never persisted. */
  cleared(): Cleared
}

/** What the store says before anyone has asked anything, and after a reset. */
const emptyAnswer: SuggestAnswer = { suggestions: {}, skipped: {} }

/**
 * @param enabled whether the `suggest` feature is on. When it is off nothing is
 *   ever asked, so no message leaves the process (constraint 6). This is a plain
 *   boolean dep rather than a `useFeature` call because `core/` has no React and
 *   no browser globals.
 */
export function createSuggestions(ports: Ports, enabled: boolean): SuggestionsStore {
  const store = createStore<SuggestAnswer>(emptyAnswer)
  /**
   * The generation counter, the repo's idiom (`branches.ts`, `resource.ts`).
   * `abandonPending` is always followed by `++latest`, so a superseded answer —
   * including one the abort made fail — can never reach the store. That is why a
   * cancellation needs no error kind of its own: it is unreachable here by
   * construction, not by inspecting the error.
   */
  let latest = 0
  let cancelTimer: (() => void) | null = null
  let inFlight: AbortController | null = null
  let clearedFields: Cleared = {}

  const abandonPending = () => {
    if (cancelTimer !== null) {
      cancelTimer()
      cancelTimer = null
    }
    if (inFlight !== null) {
      inFlight.abort()
      inFlight = null
    }
  }

  const ask = (input: AskInput) => {
    abandonPending()
    if (!enabled) return
    const mine = ++latest
    cancelTimer = ports.clock.setTimer(SUGGEST_DEBOUNCE_MS, () => {
      cancelTimer = null
      if (mine !== latest) return
      const abort = new AbortController()
      inFlight = abort
      void askSuggest(ports, input, abort.signal).then((r) => {
        if (mine !== latest) return
        inFlight = null
        // A failure reads as "nothing to suggest", never as an error the page
        // may surface: the requirements forbid showing a failed proposal as a
        // problem. The person sees the form exactly as it was.
        store.set(r.ok ? r.value : emptyAnswer)
      })
    })
  }

  const reset = () => {
    latest++
    abandonPending()
    clearedFields = {}
    store.set(emptyAnswer)
  }

  const clear = (g: Guessable) => {
    clearedFields = { ...clearedFields, [g]: true }
  }

  const clearAll = (gs: readonly Guessable[]) => {
    // Merges rather than replaces: a field cleared on its own, then a clear-all,
    // must stay cleared. Overwriting would silently let it be filled again.
    clearedFields = gs.reduce<Cleared>((acc, g) => ({ ...acc, [g]: true }), clearedFields)
  }

  return { get: store.get, subscribe: store.subscribe, ask, reset, clear, clearAll, cleared: () => clearedFields }
}
