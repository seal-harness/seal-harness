import type { SessionStatus } from './status'

/**
 * Why the message box can't send now, or null when it can.
 *
 * - `offline`: live updates are down, so a sent message could not be seen to arrive.
 * - `question`: the session waits on a question or approval; the box never answers it.
 *
 * A running turn doesn't block: the gateway starts the message's turn once the
 * running one ends (`waitsForTurn`).
 */
export type SendBlock = 'offline' | 'question'

export function sendBlock(status: SessionStatus, openQuestions: number, live: boolean): SendBlock | null {
  if (!live) return 'offline'
  if (openQuestions > 0 || status.waiting > 0) return 'question'
  return null
}

/** A message sent now waits until the running turn ends. */
export function waitsForTurn(status: SessionStatus): boolean {
  return status.state.s === 'working' || status.state.s === 'stopping'
}
