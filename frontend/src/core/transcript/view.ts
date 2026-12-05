/**
 * Which view of a session's transcript this browser shows, remembered across
 * sessions and shared with its other tabs.
 *
 * Readable is the default: a tool-heavy session renders as one collapsed row
 * after another, and the reader's own messages are what anchors them to the
 * flow. Everything is one click away and is remembered once chosen.
 */

import type { SharedKeyValuePort } from '../ports'
import { createStore, type WritableStore } from '../store'
import { DEFAULT_VIEW_MODE, type ViewMode } from './openness'

export type { ViewMode }

export const VIEW_MODE_KEY = 'seal.transcriptView'

const VALID: readonly ViewMode[] = ['readable', 'everything']

/**
 * A remembered choice, or the default when there is none or it cannot be read.
 *
 * Anything unrecognised — a near-miss like `'Everything'` or a JSON-quoted
 * `'"everything"'` — falls back to Readable. Defaulting to Everything on
 * garbage would silently invert the view this browser opens in.
 */
export function parseViewMode(raw: string | null): ViewMode {
  return typeof raw === 'string' && (VALID as readonly string[]).includes(raw) ? (raw as ViewMode) : DEFAULT_VIEW_MODE
}

/**
 * The choice for this browser: read once, kept on every change, and updated
 * when another tab changes it.
 *
 * `sharedStore`, not `tabStore`: the requirement is that changing the view in
 * one tab changes it in the others. The listener is key-guarded because
 * `sharedStore` carries other writers — `lastSeen` writes on every scroll
 * settle — and re-reading on those would re-render the session page for
 * nothing.
 */
export function createViewMode(storage: SharedKeyValuePort): WritableStore<ViewMode> {
  const read = (): ViewMode => {
    try {
      return parseViewMode(storage.get(VIEW_MODE_KEY))
    } catch {
      return DEFAULT_VIEW_MODE
    }
  }
  const store = createStore<ViewMode>(read())
  const set = (mode: ViewMode) => {
    try {
      storage.set(VIEW_MODE_KEY, mode)
    } catch {
      // Kept for this page only.
    }
    store.set(mode)
  }
  return {
    get: store.get,
    subscribe: store.subscribe,
    set,
    update: (fn) => set(fn(store.get())),
  }
}

/**
 * Follows this browser's other tabs: calls `fn` with the choice they made.
 * Returns the function that stops it. Key-guarded for the reason above.
 */
export function followViewMode(storage: SharedKeyValuePort, fn: (mode: ViewMode) => void): () => void {
  return storage.onChange((key) => {
    if (key !== null && key !== VIEW_MODE_KEY) return
    try {
      fn(parseViewMode(storage.get(VIEW_MODE_KEY)))
    } catch {
      // A blocked store cannot have a newer choice in it.
    }
  })
}
