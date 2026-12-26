import type { Result } from '../api/client'
import { createStore, type Store } from '../store'
import type { AgentFile } from './setup'

/** The calls that change a session before its first message, already bound to that session. */
export type EmptySetupApi = {
  setAgent(agent: string): Promise<Result<unknown>>
  clearAgent(): Promise<Result<unknown>>
  setPrompt(text: string, name: string): Promise<Result<unknown>>
  setFrontMatter(enabled: boolean): Promise<Result<unknown>>
}

/** What the session says about itself: its agent's name, and the agent file it uses instead, if any. */
export type SessionSays = { agent: string | null; agentFile?: string | null; frontMatter: boolean }

export type EmptySetupState = {
  /** The bound agent; null for none, or while an agent file is used. */
  agent: string | null
  /** The agent file in use; after a reload only its name is known. */
  file: Pick<AgentFile, 'name'> | null
  frontMatter: boolean
  busy: boolean
  error: string | null
}

/**
 * The setup of a session that has no messages yet: its agent, a one-off
 * agent file instead, and whether Seal adds its guidance. Each change is
 * sent at once and shown at once; a refused one is taken back, with the
 * reason. Until something is changed here, it follows what the session says.
 */
export function createEmptySetup(api: EmptySetupApi, initial: SessionSays): Store<EmptySetupState> & {
  chooseAgent(agent: string | null): Promise<void>
  useFile(file: AgentFile): Promise<void>
  /** Drop the agent file and bind `agent` again (the default one), or none. */
  removeFile(agent: string | null): Promise<void>
  setFrontMatter(enabled: boolean): Promise<void>
  /** What the session says now. */
  seen(s: SessionSays): void
} {
  // With an agent file in use, the session's agent name is the file's, not an agent's.
  const said = (s: SessionSays) => (s.agentFile ? { agent: null, file: { name: s.agentFile } } : { agent: s.agent, file: null })
  const store = createStore<EmptySetupState>({ ...said(initial), frontMatter: initial.frontMatter, busy: false, error: null })
  let touched = false
  const change = async (next: Partial<EmptySetupState>, call: () => Promise<Result<unknown>>) => {
    const before = store.get()
    touched = true
    store.set({ ...before, ...next, busy: true, error: null })
    const r = await call()
    store.set(r.ok
      ? { ...store.get(), busy: false }
      : { ...before, busy: false, error: `Seal couldn't change this: ${r.error.message}` })
  }
  const bind = (agent: string | null) => (agent === null ? api.clearAgent() : api.setAgent(agent))
  return {
    get: store.get,
    subscribe: store.subscribe,
    chooseAgent: (agent) => change({ agent, file: null }, () => bind(agent)),
    useFile: (file) => change({ agent: null, file }, () => api.setPrompt(file.content, file.name)),
    // The file is taken away first; binding none alone would leave it in use.
    removeFile: (agent) => change({ agent, file: null }, async () => {
      const r = await api.setPrompt('', '')
      return r.ok ? bind(agent) : r
    }),
    setFrontMatter: (enabled) => change({ frontMatter: enabled }, () => api.setFrontMatter(enabled)),
    seen(s) {
      if (touched) return
      const now = store.get()
      const next = said(s)
      if (now.agent !== next.agent || now.file?.name !== next.file?.name || now.frontMatter !== s.frontMatter) store.set({ ...now, ...next, frontMatter: s.frontMatter })
    },
  }
}
