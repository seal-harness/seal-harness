import { askSuggest, type Guessable, type SuggestAnswer } from '../api/suggest'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import type { Cleared } from './suggest'
import { readSuggestDebug, suggestDebug } from './suggestDebug'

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

/** The message's word count, for the trace only: the page decides whether to ask. */
const wordCount = (text: string): number =>
  text.trim().split(/\s+/).filter((w) => w !== '').length

/** What the store says before anyone has asked anything, and after a reset. */
const emptyAnswer: SuggestAnswer = { suggestions: {}, skipped: {} }

/**
 * @param enabled whether the `suggest` feature is on right now. This is read at
 *   ASK time, not captured when the store is built: the gateway's feature list
 *   arrives over the socket a moment after the page's first render, so a value
 *   captured at construction is always `false` in a real page and the feature
 *   would never ask anything. Pass a thunk.
 */
export function createSuggestions(ports: Ports, enabled: () => boolean): SuggestionsStore {
  const store = createStore<SuggestAnswer>(emptyAnswer)
  // Read the trace switch once, from the port that owns storage. Off unless the
  // person set it, so a normal page logs nothing.
  readSuggestDebug(ports.tabStore)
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
  /**
   * The message whose answer is standing (or on its way). The page is unmounted on
   * every route change, and its ask effect runs again on the next visit; without
   * this, coming back to New session would put the same message to the decision
   * model a second time to be told what it was told already.
   *
   * Keyed on the message alone, not on the whole request: `open` and `known.repo`
   * are *derived* from the form, so a guess filling the repository would otherwise
   * change the key and spend a second call re-deriving the same answer. The
   * requirements say a proposal is re-asked "as the message changes", and that is
   * exactly what this key says. `reset()` forgets it.
   */
  let standing: string | null = null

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
    if (!enabled()) {
      suggestDebug('ask skipped: the suggest feature is not advertised', { words: wordCount(input.message) })
      return
    }
    // The page asks again on every visit with the message unchanged. An answer
    // already stands (or is on its way) for it, so ask nothing and leave it
    // standing: that is what makes coming back to New session keep its guesses
    // instead of discarding them and re-running the decision model.
    if (input.message === standing) {
      suggestDebug('ask skipped: the same message has already been asked about')
      return
    }
    standing = input.message
    abandonPending()
    const mine = ++latest
    suggestDebug('ask scheduled', { words: wordCount(input.message), open: input.open.join(','), knownRepo: input.known.repo !== undefined })
    cancelTimer = ports.clock.setTimer(SUGGEST_DEBOUNCE_MS, () => {
      cancelTimer = null
      if (mine !== latest) return
      const abort = new AbortController()
      inFlight = abort
      suggestDebug('POST /api/sessions/suggest')
      void askSuggest(ports, input, abort.signal).then((r) => {
        if (mine !== latest) {
          suggestDebug('answer dropped: a newer ask superseded it')
          return
        }
        inFlight = null
        if (r.ok) {
          suggestDebug('answer', {
            guesses: Object.keys(r.value.suggestions).join(',') || 'none',
            why: r.value.why,
            skipped: Object.entries(r.value.skipped).map(([k, v]) => `${k}:${v}`).join(','),
          })
        } else {
          suggestDebug('answer failed, treated as nothing to suggest', { kind: r.error.kind, message: r.error.message })
        }
        // A failure reads as "nothing to suggest", never as an error the page
        // may surface: the requirements forbid showing a failed proposal as a
        // problem. The person sees the form exactly as it was.
        store.set(r.ok ? r.value : emptyAnswer)
      })
    })
  }

  const reset = () => {
    suggestDebug('reset: standing answer and cleared fields discarded')
    latest++
    standing = null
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
