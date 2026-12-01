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

export type EmptySetupState = {
  /** The bound agent; null for none, or while an agent file is used. */
  agent: string | null
  file: AgentFile | null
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
export function createEmptySetup(api: EmptySetupApi, initial: { agent: string | null; frontMatter: boolean }): Store<EmptySetupState> & {
  chooseAgent(agent: string | null): Promise<void>
  useFile(file: AgentFile): Promise<void>
  /** Drop the agent file and bind `agent` again (the default one), or none. */
  removeFile(agent: string | null): Promise<void>
  setFrontMatter(enabled: boolean): Promise<void>
  /** What the session says now. */
  seen(s: { agent: string | null; frontMatter: boolean }): void
} {
  const store = createStore<EmptySetupState>({ agent: initial.agent, file: null, frontMatter: initial.frontMatter, busy: false, error: null })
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
    removeFile: (agent) => change({ agent, file: null }, () => bind(agent)),
    setFrontMatter: (enabled) => change({ frontMatter: enabled }, () => api.setFrontMatter(enabled)),
    seen(s) {
      if (touched) return
      const now = store.get()
      if (now.agent !== s.agent || now.frontMatter !== s.frontMatter) store.set({ ...now, agent: s.agent, frontMatter: s.frontMatter })
    },
  }
}
