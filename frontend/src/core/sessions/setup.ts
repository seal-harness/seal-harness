import type { Result } from '../api/client'

/** A file whose text becomes the session's whole agent prompt, for this session only. */
export type AgentFile = { name: string; content: string }

/** What a new session is set up with before its first message. */
export type SessionSetup = {
  /** A repository to clone into the working folder; a blank branch is its default one. */
  repo: { url: string; branch: string } | null
  /** The agent the person chose themselves, or null for Seal's (or the repository's) default. */
  agent: string | null
  /** The person asked for no agent at all, not even the default or a repository's own. */
  noAgent?: boolean
  agentFile: AgentFile | null
  /** Whether Seal adds its own guidance and skills to the agent's prompt; Seal does unless told not to. */
  frontMatter: boolean
}

export type SetupApi = {
  setupRepo(sessionId: string, url: string, branch?: string): Promise<Result<{ message: string }>>
  setAgent(sessionId: string, agent: string): Promise<Result<unknown>>
  setPrompt(sessionId: string, text: string, name: string): Promise<Result<unknown>>
  setFrontMatter(sessionId: string, enabled: boolean): Promise<Result<unknown>>
  /** Keep the address for next time's suggestions. */
  remember(url: string): Promise<Result<unknown>>
  /** Run the session without an agent. */
  clearAgent(sessionId: string): Promise<Result<unknown>>
}

/** Whether anything has to happen between creating the session and sending its first message. */
export function needsSetup(s: SessionSetup): boolean {
  return s.repo !== null || s.agentFile !== null || !s.frontMatter || s.noAgent === true
}

/**
 * Set up a created session, in order: clone the repository; then either use
 * the agent file, or put back the agent the person chose (a repository with
 * its own agents.md would otherwise replace it), or take away the agent Seal
 * bound when the person chose none; then leave out Seal's
 * guidance if asked. The first step that fails stops the rest and says why.
 */
export async function prepareSession(api: SetupApi, sessionId: string, s: SessionSetup): Promise<Result<unknown>> {
  const fail = (r: Result<unknown>, what: string): Result<unknown> =>
    r.ok ? r : { ok: false, error: { ...r.error, message: `Seal couldn't ${what}: ${r.error.message}` } }

  if (s.repo) {
    const url = s.repo.url.trim()
    const branch = s.repo.branch.trim()
    const r = await api.setupRepo(sessionId, url, branch || undefined)
    if (!r.ok) return fail(r, `set up ${url}`)
    // Only a help for next time; a failure here changes nothing for this session.
    await api.remember(url)
  }
  if (s.agentFile) {
    const r = await api.setPrompt(sessionId, s.agentFile.content, s.agentFile.name)
    if (!r.ok) return fail(r, `use the agent file ${s.agentFile.name}`)
  } else if (s.agent !== null && s.repo) {
    const r = await api.setAgent(sessionId, s.agent)
    if (!r.ok) return fail(r, `switch to the agent ${s.agent}`)
  } else if (s.noAgent) {
    const r = await api.clearAgent(sessionId)
    if (!r.ok) return fail(r, 'run the session without an agent')
  }
  if (!s.frontMatter) {
    const r = await api.setFrontMatter(sessionId, false)
    if (!r.ok) return fail(r, 'leave out its guidance and skills')
  }
  return { ok: true, value: null }
}
