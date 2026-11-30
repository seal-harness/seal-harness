import type { KeyValuePort } from '../ports'
import { createStore, type Store } from '../store'

export type DraftState = { text: string; saved: boolean }

export interface Drafts {
  /** The draft of one session in this tab, kept current as it changes. */
  draft(sessionId: string): Store<DraftState>
  set(sessionId: string, text: string): void
}

const key = (sessionId: string) => `seal.draft.${sessionId}`

/**
 * Unsent message text, one draft per session in this tab. It is kept in
 * the tab's own storage so it survives a reload; `saved` is false when the
 * browser refused to store it.
 */
export function createDrafts(tabStore: KeyValuePort): Drafts {
  const stores = new Map<string, ReturnType<typeof createStore<DraftState>>>()
  const storeFor = (id: string) => {
    let s = stores.get(id)
    if (!s) {
      s = createStore<DraftState>({ text: tabStore.get(key(id)) ?? '', saved: true })
      stores.set(id, s)
    }
    return s
  }
  return {
    draft: storeFor,
    set(id, text) {
      let saved = true
      try {
        if (text) tabStore.set(key(id), text)
        else tabStore.remove(key(id))
      } catch {
        saved = false
      }
      storeFor(id).set({ text, saved })
    },
  }
}

/** Text that the gateway runs as a slash command rather than sending to the agent. */
export function isCommand(text: string): boolean {
  return /^\/[a-z]/i.test(text.trimStart())
}
