import type { KeyValuePort } from '../ports'
import { createStore, type Store } from '../store'

/** `unsure`: the last Send got no answer, so the message may or may not have arrived. */
export type DraftState = { text: string; saved: boolean; unsure: boolean }

export interface Drafts {
  /** The draft of one session in this tab, kept current as it changes. */
  draft(sessionId: string): Store<DraftState>
  set(sessionId: string, text: string): void
  /** A Send of this draft starts; until it is answered, the draft is marked unsure, also across a reload. */
  sending(sessionId: string): void
  /** The gateway took `text`: only that text leaves the draft, and the mark goes. */
  sent(sessionId: string, text: string): void
  /** The gateway refused the Send: the text stays, the mark goes. */
  notSent(sessionId: string): void
  /**
   * A message a start didn't take goes back in the box, unless something was
   * typed there since; what is there then is the person's own.
   */
  restore(sessionId: string, text: string): void
  /** The person has seen the mark and put it away. */
  dismiss(sessionId: string): void
}

const key = (sessionId: string) => `seal.draft.${sessionId}`
const unsureKey = (sessionId: string) => `seal.draft-unsure.${sessionId}`

/** What is left of the draft once `sent` went out: what was typed after it, or the draft as it is when it was changed in between. */
export function afterSend(current: string, sent: string): string {
  return current.startsWith(sent) ? current.slice(sent.length).trimStart() : current
}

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
      s = createStore<DraftState>({ text: tabStore.get(key(id)) ?? '', saved: true, unsure: tabStore.get(unsureKey(id)) !== null })
      stores.set(id, s)
    }
    return s
  }
  const setText = (id: string, text: string) => {
    let saved = true
    try {
      if (text) tabStore.set(key(id), text)
      else tabStore.remove(key(id))
    } catch {
      saved = false
    }
    storeFor(id).update((d) => ({ ...d, text, saved }))
  }
  const setUnsure = (id: string, unsure: boolean) => {
    try {
      if (unsure) tabStore.set(unsureKey(id), '1')
      else tabStore.remove(unsureKey(id))
    } catch {
      // The mark still shows on this page; only a reload can lose it.
    }
    storeFor(id).update((d) => (d.unsure === unsure ? d : { ...d, unsure }))
  }
  return {
    draft: storeFor,
    set: setText,
    sending: (id) => setUnsure(id, true),
    sent(id, text) {
      setText(id, afterSend(storeFor(id).get().text, text))
      setUnsure(id, false)
    },
    notSent: (id) => setUnsure(id, false),
    restore(id, text) {
      // Taken at the start, the text is gone from the box; a start that kept the
      // message here puts it back, and never over something typed since.
      if (text !== '' && storeFor(id).get().text === '') setText(id, text)
    },
    dismiss: (id) => setUnsure(id, false),
  }
}

/** Text that the gateway runs as a slash command rather than sending to the agent. */
export function isCommand(text: string): boolean {
  return /^\/[a-z]/i.test(text.trimStart())
}
