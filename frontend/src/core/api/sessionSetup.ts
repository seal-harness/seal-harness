import { arr, obj, str } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

/** Cloning can take a while; Seal answers once the clone is done or failed. */
export const SETUP_REPO_DEADLINE_MS = 120_000

const path = (id: string, what: string) => `/api/sessions/${encodeURIComponent(id)}/${what}`
const ok = (v: unknown) => v

/**
 * Clone a repository into a new session's working folder. A blank branch
 * means the repository's default one and is left out. Seal records the
 * clone, or why it failed, in the session.
 */
export const setupRepo = (ports: Ports, sessionId: string, url: string, branch?: string): Promise<Result<{ message: string }>> => {
  const b = branch?.trim()
  return request(
    ports,
    { method: 'POST', path: path(sessionId, 'setup-repo'), body: b ? { url: url.trim(), branch: b } : { url: url.trim() } },
    (v) => {
      const m = (v as { message?: unknown } | null)?.message
      return { message: typeof m === 'string' ? m : '' }
    },
    SETUP_REPO_DEADLINE_MS,
  )
}

/** Bind an agent to the session. */
export const setSessionAgent = (ports: Ports, sessionId: string, agent: string): Promise<Result<unknown>> =>
  request(ports, { method: 'PUT', path: path(sessionId, 'agent'), body: { agent } }, ok)

/** Whether Seal adds its own guidance and skills to the agent's prompt. */
export const setSealFrontMatter = (ports: Ports, sessionId: string, enabled: boolean): Promise<Result<unknown>> =>
  request(ports, { method: 'PUT', path: path(sessionId, 'seal-front-matter'), body: { enabled } }, ok)

/** Use a file's text as the session's whole agent prompt instead of an agent; Seal unbinds the agent. */
export const setSessionPrompt = (ports: Ports, sessionId: string, prompt: string, name: string): Promise<Result<unknown>> =>
  request(ports, { method: 'PUT', path: path(sessionId, 'prompt'), body: name.trim() ? { prompt, name } : { prompt } }, ok)

/** The repository addresses used before, most recent first. */
export const getRepoHistory = (ports: Ports): Promise<Result<string[]>> =>
  request(ports, { method: 'GET', path: '/api/ui/state' }, (v, at) => obj({ repo_history: (x, a) => (x == null ? [] : arr(str)(x, a)) })(v, at).repo_history)

/** Remember a repository address for the next time. */
export const addRepoHistory = (ports: Ports, url: string): Promise<Result<unknown>> =>
  request(ports, { method: 'POST', path: '/api/ui/repos', body: { url: url.trim() } }, ok)
