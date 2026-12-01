import { getAttachmentSettings, type AttachmentLimits, type AttachmentSettings } from '../api/attachments'
import type { Result } from '../api/client'
import type { Ports } from '../ports'
import type { ChangeFeed } from '../settings/live'
import { createStore, type Store } from '../store'

export type AttachmentLimitsSource = Store<AttachmentSettings | null> & {
  /** The limits in effect, or null while not known. */
  limits(): AttachmentLimits | null
  /** Load them if they aren't known yet (and no load is running). */
  need(): void
  /** Load them again; during a load, exactly one more load follows it. */
  refresh(): void
  /** Show what a save answered. */
  put(s: AttachmentSettings): void
  /**
   * Load again after a reconnect, once they were needed. The gateway sends
   * no change frame for these limits yet, so a change made elsewhere shows
   * after the next reconnect, or after a page reload.
   */
  follow(live: ChangeFeed): () => void
}

/** The attachment limits in effect, loaded only when something first needs them. */
export function createAttachmentLimits(load: () => Promise<Result<AttachmentSettings>>): AttachmentLimitsSource {
  const store = createStore<AttachmentSettings | null>(null)
  let busy = false
  let again = false
  let wanted = false
  let changes = 0
  const run = () => {
    if (busy) { again = true; return }
    busy = true
    const changesAtStart = changes
    void load().then((r) => {
      busy = false
      if (r.ok && changes === changesAtStart) store.set(r.value)
      if (again) { again = false; run() }
    })
  }
  return {
    get: store.get,
    subscribe: store.subscribe,
    limits: () => store.get()?.limits ?? null,
    need() {
      wanted = true
      if (store.get() === null && !busy) run()
    },
    refresh() {
      wanted = true
      run()
    },
    put(s) {
      changes++
      store.set(s)
    },
    follow(live) {
      let wasLive = live.state.get().s === 'live'
      return live.state.subscribe(() => {
        const isLive = live.state.get().s === 'live'
        if (isLive && !wasLive && wanted) run()
        wasLive = isLive
      })
    },
  }
}

const shared = new WeakMap<Ports, AttachmentLimitsSource>()

/** The one source of the limits for this app, shared by Settings and every message box. */
export function attachmentLimits(ports: Ports): AttachmentLimitsSource {
  let s = shared.get(ports)
  if (!s) {
    s = createAttachmentLimits(() => getAttachmentSettings(ports))
    shared.set(ports, s)
  }
  return s
}
