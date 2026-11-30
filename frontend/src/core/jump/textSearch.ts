/**
 * Searching message text from "Jump to", as the person types.
 *
 *   const t = createTextSearch(ports)
 *   t.set(query)     after a pause in typing, asks the gateway once
 *   t.get()          { query, phase: idle | waiting | ready | failed, matches }
 *   t.close()        cancels a pending ask; later answers are ignored
 *
 * Typing never sends a request per key: a request goes out only once the
 * text has stayed the same for a moment, and only for two characters or
 * more. An answer is used only when it is for the text typed last, so a
 * late answer never replaces a newer one. Matches for the previous text
 * stay shown while the next answer is awaited.
 */

import { searchSessions } from '../api/sessions'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import type { TextMatch } from './search'

export const DEBOUNCE_MS = 250
export const MIN_LENGTH = 2
/** The gateway refuses longer text. */
export const MAX_LENGTH = 200

export type TextSearchState = {
  query: string
  phase: 'idle' | 'waiting' | 'ready' | 'failed'
  matches: readonly TextMatch[]
}

const IDLE: TextSearchState = { query: '', phase: 'idle', matches: [] }

export function createTextSearch(ports: Ports): Store<TextSearchState> & { set(query: string): void; close(): void } {
  const store = createStore<TextSearchState>(IDLE)
  let cancel: (() => void) | null = null
  let latest = 0
  let closed = false

  const ask = (query: string, mine: number) => {
    void searchSessions(ports, query).then((r) => {
      if (closed || mine !== latest) return
      store.set(r.ok ? { query, phase: 'ready', matches: r.value } : { query, phase: 'failed', matches: [] })
    })
  }

  return {
    get: store.get,
    subscribe: store.subscribe,
    set(raw) {
      const query = raw.trim().slice(0, MAX_LENGTH)
      if (closed || query === store.get().query) return
      cancel?.()
      cancel = null
      const mine = ++latest
      if (query.length < MIN_LENGTH) {
        store.set({ ...IDLE, query })
        return
      }
      store.set({ query, phase: 'waiting', matches: store.get().matches })
      cancel = ports.clock.setTimer(DEBOUNCE_MS, () => {
        cancel = null
        ask(query, mine)
      })
    },
    close() {
      closed = true
      cancel?.()
    },
  }
}
