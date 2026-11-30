import type { SessionInfo } from '../wire/session'

/**
 * Who answers in a session, as every place on its page names it: its agent,
 * or Seal when it has none. The gateway binds the default agent when the
 * session is made, so a session without one really runs without an agent.
 */
export const NO_AGENT = 'Seal'

export function agentName(session: SessionInfo | undefined): string {
  return session?.agent || NO_AGENT
}

/** The provider a session's messages go to, from its runtime (`session:<provider>`); null when unknown. */
export function providerName(session: SessionInfo | undefined): string | null {
  const runtime = session?.runtime ?? ''
  const name = runtime.startsWith('session:') ? runtime.slice('session:'.length) : ''
  return name || null
}
