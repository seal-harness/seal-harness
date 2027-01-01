import { createStore, type Store } from '../store'

/** Which of the two captures the person last asked for — the one the band and the dialog answer to. */
export type LastAction = 'record' | 'screenshot' | null

export type ActionRecord = Store<{ last: LastAction }> & { set(last: LastAction): void }

export function createActionRecord(): ActionRecord {
  const store = createStore<{ last: LastAction }>({ last: null })
  return {
    get: store.get,
    subscribe: store.subscribe,
    set: (last) => { if (store.get().last !== last) store.set({ last }) },
  }
}
