import type { KeyValuePort } from '../ports'
import { createStore, type Store } from '../store'

/** What the editor of a settings list shows: one item, the form for a new one, or nothing. */
export type Selection = { kind: 'item'; id: string } | { kind: 'new' } | { kind: 'none' }

const key = (area: string) => `seal.settings.${area}.selected`

function read(tab: KeyValuePort, area: string): Selection {
  const v = tab.get(key(area))
  if (v === null) return { kind: 'none' }
  return v === '' ? { kind: 'new' } : { kind: 'item', id: v }
}

/** The chosen item of one settings area, kept in this tab so it survives leaving the page. */
export function createSelection(tab: KeyValuePort, area: string): Store<Selection> & { choose(s: Selection): void } {
  const store = createStore<Selection>(read(tab, area))
  return {
    get: store.get,
    subscribe: store.subscribe,
    choose(s) {
      try {
        if (s.kind === 'none') tab.remove(key(area))
        else tab.set(key(area), s.kind === 'new' ? '' : s.id)
      } catch { /* kept for this page only */ }
      store.set(s)
    },
  }
}

/** The selection to show: the chosen item while it exists, else the first item. */
export function shown(s: Selection, ids: readonly string[]): Selection {
  if (s.kind === 'new') return s
  if (s.kind === 'item' && ids.includes(s.id)) return s
  const first = ids[0]
  return first === undefined ? { kind: 'none' } : { kind: 'item', id: first }
}
