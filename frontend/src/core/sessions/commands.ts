import { createStore, type Store } from '../store'

/** What the gateway answers to a sent message. `response` and `sessionId` come only with a command. */
export type SendReply = { kind: string; response: string | null; sessionId: string | null }

/** A command's output. It is shown on this page only and never saved in the transcript. */
export type CommandOutput = { key: string; command: string; text: string }

/**
 * What the page does with a reply: show a command's output, and open the
 * session a command started (`/new`). A plain message's reply arrives in the
 * transcript instead.
 */
export function replyEffect(sent: string, r: SendReply): { output: Omit<CommandOutput, 'key'> | null; open: string | null } {
  if (r.kind !== 'slash' && r.kind !== 'answer') return { output: null, open: null }
  return { output: { command: sent.trim(), text: r.response?.trim() ? r.response : '(no output)' }, open: r.sessionId }
}

/** The page's command outputs, oldest first; only the newest `keep` are kept. */
export function createCommandOutputs(keep = 5): Store<readonly CommandOutput[]> & {
  add(o: Omit<CommandOutput, 'key'>): void
  dismiss(key: string): void
} {
  const store = createStore<readonly CommandOutput[]>([])
  let n = 0
  return {
    get: store.get,
    subscribe: store.subscribe,
    add: (o) => store.update((all) => [...all, { ...o, key: `cmd-${++n}` }].slice(-keep)),
    dismiss: (key) => store.update((all) => all.filter((o) => o.key !== key)),
  }
}
