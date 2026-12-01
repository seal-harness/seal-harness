import { arr, obj, str } from '../decode'
import { agent, type Agent } from './agents'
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

/** The model, provider and repository chosen when a session was last started; blank ones mean none was chosen. */
export type LastOptions = { provider: string; model: string; repo: string }

/** What Seal remembers for the new-session page. */
export type UiState = { last: LastOptions | null; typedModels: string[]; repoHistory: string[] }

const strings = (x: unknown, a?: string) => (x == null ? [] : arr(str)(x, a))
const text = (x: unknown) => (typeof x === 'string' ? x : '')

/** The remembered choices, the model names typed before and the repository addresses used before, most recent first. */
export const getUiState = (ports: Ports): Promise<Result<UiState>> =>
  request(ports, { method: 'GET', path: '/api/ui/state' }, (v, at) => {
    const o = obj({ last_options: (x) => x, custom_models: strings, repo_history: strings })(v, at)
    const l = o.last_options
    const last = typeof l === 'object' && l !== null
      ? { provider: text((l as Record<string, unknown>).provider), model: text((l as Record<string, unknown>).model), repo: text((l as Record<string, unknown>).repo) }
      : null
    return { last, typedModels: o.custom_models, repoHistory: o.repo_history }
  })

/** Remember the choices for the next new session, in the shape the old app reads as well. */
export const putLastOptions = (ports: Ports, o: LastOptions & { typed: boolean }): Promise<Result<unknown>> =>
  request(ports, { method: 'PUT', path: '/api/ui/state', body: { kind: 'provider', provider: o.provider, model: o.model, useCustomModel: o.typed, repo: o.repo } }, ok)

/** Remember a model name that was typed rather than picked from a list. */
export const addTypedModel = (ports: Ports, model: string): Promise<Result<unknown>> =>
  request(ports, { method: 'POST', path: '/api/ui/custom-models', body: { model: model.trim() } }, ok)

/** The agents a session can use: its working folder's own (e.g. a cloned repository's) and the user's. */
export const listSessionAgents = (ports: Ports, sessionId: string): Promise<Result<Agent[]>> =>
  request(ports, { method: 'GET', path: path(sessionId, 'agents') }, arr(agent))

/** Run the session without an agent. */
export const clearSessionAgent = (ports: Ports, sessionId: string): Promise<Result<unknown>> =>
  request(ports, { method: 'PUT', path: path(sessionId, 'agent'), body: { agent: '' } }, ok)
