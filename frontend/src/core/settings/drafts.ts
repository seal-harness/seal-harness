import { str, type Decoder } from '../decode'
import type { KeyValuePort } from '../ports'
import { createStore, type Store } from '../store'

/**
 * Unsaved edits per item, and the stored version each draft started from:
 * its fields in `bases`, and Seal's version of it in `versions` when Seal
 * sent one. `kept` is false when this tab refused to store them.
 */
export type DraftsState<F> = {
  items: Readonly<Record<string, F>>
  bases: Readonly<Record<string, F>>
  versions: Readonly<Record<string, string>>
  kept: boolean
}

export type SettingsDrafts<F> = Store<DraftsState<F>> & {
  /**
   * Store the edited fields of one item, or forget them with `null`. `base`
   * is the stored version the edit started from, and `version` Seal's
   * version of it; both are taken only when the draft starts, so later
   * edits keep the first ones.
   */
  set(id: string, fields: F | null, base?: F, version?: string | null): void
  /** Count the draft as started from `base` (and `version`) now: the person chose to keep it over a newer version. */
  rebase(id: string, base: F, version?: string | null): void
}

const key = (area: string) => `seal.settings.${area}.drafts`
const baseKey = (area: string) => `seal.settings.${area}.bases`
const versionKey = (area: string) => `seal.settings.${area}.versions`

function read<F>(tab: KeyValuePort, k: string, decode: Decoder<F>): Record<string, F> {
  let parsed: unknown
  try { parsed = JSON.parse(tab.get(k) ?? '{}') } catch { return {} }
  if (typeof parsed !== 'object' || parsed === null) return {}
  const out: Record<string, F> = {}
  for (const [id, v] of Object.entries(parsed)) {
    try { out[id] = decode(v) } catch { /* a damaged draft is dropped */ }
  }
  return out
}

function write(tab: KeyValuePort, k: string, items: Record<string, unknown>) {
  if (Object.keys(items).length === 0) tab.remove(k)
  else tab.set(k, JSON.stringify(items))
}

/**
 * Unsaved settings edits of one area, kept in this tab so they survive
 * leaving the page and reloading it. Never used for secret values.
 */
export function createSettingsDrafts<F>(tab: KeyValuePort, area: string, decode: Decoder<F>): SettingsDrafts<F> {
  const store = createStore<DraftsState<F>>({
    items: read(tab, key(area), decode),
    bases: read(tab, baseKey(area), decode),
    versions: read(tab, versionKey(area), str),
    kept: true,
  })
  const keep = (items: Record<string, F>, bases: Record<string, F>, versions: Record<string, string>) => {
    let kept = true
    try {
      write(tab, key(area), items)
      write(tab, baseKey(area), bases)
      write(tab, versionKey(area), versions)
    } catch {
      kept = false
    }
    store.set({ items, bases, versions, kept })
  }
  return {
    get: store.get,
    subscribe: store.subscribe,
    set(id, fields, base, version) {
      const items = { ...store.get().items }
      const bases = { ...store.get().bases }
      const versions = { ...store.get().versions }
      if (fields === null) {
        delete items[id]
        delete bases[id]
        delete versions[id]
      } else {
        if (items[id] === undefined && base !== undefined) bases[id] = base
        if (items[id] === undefined && version) versions[id] = version
        items[id] = fields
      }
      keep(items, bases, versions)
    },
    rebase(id, base, version) {
      const { items, bases, versions } = store.get()
      if (items[id] === undefined) return
      const nextVersions = { ...versions }
      if (version) nextVersions[id] = version
      else delete nextVersions[id]
      keep({ ...items }, { ...bases, [id]: base }, nextVersions)
    },
  }
}

/**
 * Whether the stored item changed elsewhere since a draft of it started:
 * `none` when there is no draft, the item is still the version the draft
 * started from, or it now matches the draft; `changed` otherwise; `unknown`
 * when the draft's start isn't known, so Seal can't tell.
 */
export type Drift = 'none' | 'changed' | 'unknown'

export function driftOf<F>(draft: F | undefined, base: F | undefined, now: F, same: (a: F, b: F) => boolean): Drift {
  if (draft === undefined) return 'none'
  if (base === undefined) return 'unknown'
  if (same(base, now) || same(draft, now)) return 'none'
  return 'changed'
}
