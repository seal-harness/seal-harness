/**
 * How much of the transcript this reader sees: three numbered positions on
 * one scale, from less detail to more. One level for the reader, applying to
 * every session, kept across this browser's tabs and restarts.
 *
 *   const detail = detailFor(ports.sharedStore)
 *   detail.get()            { level, kept }: kept is false when the browser refused to store it
 *   detail.choose(2)
 *
 * A session opens at the first position until someone chooses another.
 */

import type { SharedKeyValuePort } from '../ports'
import { createStore, type Store } from '../store'

/** How many positions the scale has. */
export const LEVELS = 3

/** The position that shows the most, and the last on the scale. */
export const MOST = LEVELS

/**
 * What each position shows, as one line: index `i` is position `i + 1`.
 * Read out to assistive technology and shown on hover, never permanently.
 */
export const HINTS: readonly string[] = [
  'Your message, one line for the work it took, and the turn’s reply.',
  'Every reply in the turn, and each tool step as one line.',
  'Everything: thinking, each step’s input and result, what the model was sent, and each row’s model, tokens and time.',
]

/** Where the level is kept. */
export const LEVEL_KEY = 'seal.detail'

/**
 * A stored level as a position: a whole number on the scale, and the first
 * position for nothing stored or anything that is not one. Total, so a
 * corrupted or hand-edited value cannot leave the transcript in no position
 * at all.
 */
export function readLevel(stored: string | null): number {
  if (stored === null || !/^[1-9]\d*$/.test(stored)) return 1
  return Math.min(MOST, Number(stored))
}

export type DetailChoice = { level: number; kept: boolean }
export type Detail = Store<DetailChoice> & { choose(level: number): void }

export function createDetail(storage: SharedKeyValuePort): Detail {
  // Reading is not writing: someone who never touches the control stores nothing.
  const store = createStore<DetailChoice>({ level: readLevel(storage.get(LEVEL_KEY)), kept: true })
  storage.onChange((key) => {
    if (key === null || key === LEVEL_KEY) store.set({ level: readLevel(storage.get(LEVEL_KEY)), kept: true })
  })
  return {
    get: store.get,
    subscribe: store.subscribe,
    choose(level) {
      const next = Math.min(MOST, Math.max(1, level))
      // The position it is already on is not news: nothing to tell, nothing to store.
      if (next === store.get().level) return
      let kept = true
      try {
        storage.set(LEVEL_KEY, String(next))
      } catch {
        kept = false
      }
      store.set({ level: next, kept })
    },
  }
}

const shared = new WeakMap<SharedKeyValuePort, Detail>()

/** The one level for this storage, so every part of the page agrees. */
export function detailFor(storage: SharedKeyValuePort): Detail {
  let d = shared.get(storage)
  if (!d) {
    d = createDetail(storage)
    shared.set(storage, d)
  }
  return d
}
