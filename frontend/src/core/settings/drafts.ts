import type { Decoder } from '../decode'
import type { KeyValuePort } from '../ports'
import { createStore, type Store } from '../store'

/** Unsaved edits per item. `kept` is false when this tab refused to store them. */
export type DraftsState<F> = { items: Readonly<Record<string, F>>; kept: boolean }

export type SettingsDrafts<F> = Store<DraftsState<F>> & {
  /** Store the edited fields of one item, or forget them with `null`. */
  set(id: string, fields: F | null): void
}

const key = (area: string) => `seal.settings.${area}.drafts`

function read<F>(tab: KeyValuePort, area: string, decode: Decoder<F>): Record<string, F> {
  let parsed: unknown
  try { parsed = JSON.parse(tab.get(key(area)) ?? '{}') } catch { return {} }
  if (typeof parsed !== 'object' || parsed === null) return {}
  const out: Record<string, F> = {}
  for (const [id, v] of Object.entries(parsed)) {
    try { out[id] = decode(v) } catch { /* a damaged draft is dropped */ }
  }
  return out
}

/**
 * Unsaved settings edits of one area, kept in this tab so they survive
 * leaving the page and reloading it. Never used for secret values.
 */
export function createSettingsDrafts<F>(tab: KeyValuePort, area: string, decode: Decoder<F>): SettingsDrafts<F> {
  const store = createStore<DraftsState<F>>({ items: read(tab, area, decode), kept: true })
  return {
    get: store.get,
    subscribe: store.subscribe,
    set(id, fields) {
      const items = { ...store.get().items }
      if (fields === null) delete items[id]
      else items[id] = fields
      let kept = true
      try {
        if (Object.keys(items).length === 0) tab.remove(key(area))
        else tab.set(key(area), JSON.stringify(items))
      } catch {
        kept = false
      }
      store.set({ items, kept })
    },
  }
}
