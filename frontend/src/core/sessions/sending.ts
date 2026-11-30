import type { SessionStatus } from './status'

/**
 * Why the message box can't send now, or null when it can.
 *
 * - `offline`: live updates are down, so a sent message could not be seen to arrive.
 * - `question`: the session waits on a question or approval; the box never answers it.
 * - `turn`: a turn runs. The gateway has no visible queue yet: a message sent now would
 *   wait unseen, and a Stop would end it too.
 */
export type SendBlock = 'offline' | 'question' | 'turn'

export function sendBlock(status: SessionStatus, openQuestions: number, live: boolean): SendBlock | null {
  if (!live) return 'offline'
  if (openQuestions > 0 || status.waiting > 0) return 'question'
  if (status.state.s === 'working' || status.state.s === 'stopping') return 'turn'
  return null
}
