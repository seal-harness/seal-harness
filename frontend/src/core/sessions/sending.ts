import type { SessionStatus } from './status'

/**
 * Why the message box can't send now, or null when it can.
 *
 * - `question`: the session waits on a question or approval; the box never answers it.
 * - `turn`: a turn runs. The gateway has no visible queue yet: a message sent now would
 *   wait unseen, and a Stop would end it too.
 */
export type SendBlock = 'question' | 'turn'

export function sendBlock(status: SessionStatus, openQuestions: number): SendBlock | null {
  if (openQuestions > 0 || status.waiting > 0) return 'question'
  if (status.state.s === 'working' || status.state.s === 'stopping') return 'turn'
  return null
}
