/**
 * A small observable value. React reads `get()` through
 * useSyncExternalStore, so `get()` returns the same object until a change
 * is published.
 */
export interface Store<T> {
  get(): T
  subscribe(fn: () => void): () => void
}

export interface WritableStore<T> extends Store<T> {
  /** Replace the value and tell subscribers at once. */
  set(next: T): void
  update(fn: (prev: T) => T): void
}

export function createStore<T>(initial: T): WritableStore<T> {
  let value = initial
  const listeners = new Set<() => void>()
  const set = (next: T) => {
    if (Object.is(next, value)) return
    value = next
    listeners.forEach((fn) => fn())
  }
  return {
    get: () => value,
    subscribe(fn) {
      listeners.add(fn)
      return () => listeners.delete(fn)
    },
    set,
    update: (fn) => set(fn(value)),
  }
}

/**
 * A store for fast streams: changes apply at once to the working value, but
 * subscribers hear about them at most once per frame, with the latest value.
 */
export function createFrameStore<T>(
  initial: T,
  frames: { request(fn: () => void): () => void },
): WritableStore<T> & { working(): T } {
  let working = initial
  const published = createStore(initial)
  let pending = false
  const set = (next: T) => {
    working = next
    if (pending) return
    pending = true
    frames.request(() => {
      pending = false
      published.set(working)
    })
  }
  return {
    get: published.get,
    subscribe: published.subscribe,
    working: () => working,
    set,
    update: (fn) => set(fn(working)),
  }
}
