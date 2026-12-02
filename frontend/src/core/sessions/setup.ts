import type { Result } from '../api/client'

/** A file whose text becomes the session's whole agent prompt, for this session only. */
export type AgentFile = { name: string; content: string }

/** What a new session is set up with before its first message. */
export type SessionSetup = {
  /** A repository to clone into the working folder; a blank branch is its default one. */
  repo: { url: string; branch: string } | null
  /** The agent the person chose themselves, or null for Seal's default (or, with a repository, the repository's own). */
  agent: string | null
  /** The person asked for no agent at all, not even the default or a repository's own. */
  noAgent?: boolean
  agentFile: AgentFile | null
  /** Whether Seal adds its own guidance and skills to the agent's prompt; Seal does unless told not to. */
  frontMatter: boolean
}

export type SetupApi = {
  setupRepo(sessionId: string, url: string, branch?: string): Promise<Result<{ message: string }>>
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

/** What the new-session page holds: the repository (step one) and the agent picks (step two). */
export type SetupForm = {
  repo: { url: string; branch: string } | null
  agent: string | null
  noAgent: boolean
  agentFile: AgentFile | null
  frontMatter: boolean
}

/**
 * What a new session is set up with. The agents from Settings can always be
 * chosen, and None means no agent. With a repository and no agent chosen,
 * the repository brings its own (its .agents/agents.md, or Seal's default
 * agent when it has none); a chosen agent or None wins over it. An agent
 * file is not used with a repository; it stays on the page in case the
 * repository is taken away again. Without a repository an agent file
 * replaces the agent.
 */
export function setupFor(f: SetupForm): SessionSetup {
  if (f.repo) {
    return {
      repo: { url: f.repo.url.trim(), branch: f.repo.branch.trim() },
      agent: f.noAgent ? null : f.agent,
      noAgent: f.noAgent,
      agentFile: null,
      frontMatter: f.frontMatter,
    }
  }
  return {
    repo: null,
    agent: f.agentFile || f.noAgent ? null : f.agent,
    noAgent: f.noAgent && !f.agentFile,
    agentFile: f.agentFile,
    frontMatter: f.frontMatter,
  }
}

/**
 * Set up a created session, in order: use the agent file, or take away the
 * agent Seal bound when the person chose none; leave out Seal's guidance if
 * asked; then clone the repository. The session's own settings come first,
 * so the prompt Seal records with the clone is the one the session runs,
 * and a choice made here is one the repository's agents.md does not replace.
 * The first step that fails stops the rest and says why.
 */
export async function prepareSession(api: SetupApi, sessionId: string, s: SessionSetup): Promise<Result<unknown>> {
  const fail = (r: Result<unknown>, what: string): Result<unknown> =>
    r.ok ? r : { ok: false, error: { ...r.error, message: `Seal couldn't ${what}: ${r.error.message}` } }

  if (s.agentFile) {
    const r = await api.setPrompt(sessionId, s.agentFile.content, s.agentFile.name)
    if (!r.ok) return fail(r, `use the agent file ${s.agentFile.name}`)
  } else if (s.noAgent) {
    const r = await api.clearAgent(sessionId)
    if (!r.ok) return fail(r, 'run the session without an agent')
  }
  if (!s.frontMatter) {
    const r = await api.setFrontMatter(sessionId, false)
    if (!r.ok) return fail(r, 'leave out its guidance and skills')
  }
  if (s.repo) {
    const url = s.repo.url.trim()
    const branch = s.repo.branch.trim()
    const r = await api.setupRepo(sessionId, url, branch || undefined)
    if (!r.ok) return fail(r, `set up ${url}`)
    // Only a help for next time; a failure here changes nothing for this session.
    await api.remember(url)
  }
  return { ok: true, value: null }
}

/** The name a pasted agent definition goes by when its text names none. */
export const PASTED_AGENT = 'Pasted definition'

/**
 * The one-off agent definition from a file's text or a pasted one, or why
 * it can't be used: Seal takes an empty text as no definition at all.
 */
export function agentFileFrom(name: string, content: string): { ok: true; file: AgentFile } | { ok: false; problem: string } {
  if (content.trim() === '') return { ok: false, problem: name === PASTED_AGENT ? 'Paste the agent definition first.' : `${name} is empty, so it can't be the agent's prompt.` }
  return { ok: true, file: { name, content } }
}
