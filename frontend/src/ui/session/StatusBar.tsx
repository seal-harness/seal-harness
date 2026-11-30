import type { SessionStatus } from '../../core/sessions/status'
import { clockTime, tokensText } from '../../core/transcript/messages'
import type { SessionInfo } from '../../core/wire/session'

/** The line under the message box: only figures the gateway sent; nothing when it sent none. */
export function StatusBar({ session, status }: { session: SessionInfo | undefined; status: SessionStatus }) {
  const tokens = session?.tokensUsed
  const running = status.state.s === 'working' || status.state.s === 'stopping'
  const since = running && status.since ? clockTime(status.since) : ''
  if (tokens == null && !since) return null
  return (
    <div className="statusbar">
      {tokens != null && <span>{tokensText(tokens)} used</span>}
      {since && <span className="push">Working since <time dateTime={status.since ?? undefined}>{since}</time></span>}
    </div>
  )
}

/** Under the transcript while a turn runs. */
export function WorkingLine({ agent, status }: { agent: string; status: SessionStatus }) {
  if (status.state.s !== 'working' || status.waiting > 0) return null
  return (
    <div style={{ margin: '0 32px 12px', flexShrink: 0 }}>
      <span className="result is-working"><span className="spin" aria-hidden="true" />{agent} is working. You can stop this turn at any time.</span>
    </div>
  )
}
