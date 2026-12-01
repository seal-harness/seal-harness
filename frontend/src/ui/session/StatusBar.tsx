import type { SessionStatus } from '../../core/sessions/status'
import { clockTime, tokensText } from '../../core/transcript/messages'

/**
 * The line under the message box: only figures the gateway sent; nothing when it sent none.
 * The token figure is the session's total (`tokensTotal`), never the size of the last request.
 */
export function StatusBar({ status, offlineSince = null, tokensTotal = null }: {
  status: SessionStatus; offlineSince?: string | null; tokensTotal?: number | null
}) {
  const tokens = tokensTotal !== null && <span>{tokensText(tokensTotal)} used</span>
  if (offlineSince) {
    return <div className="statusbar">{tokens}<span className="push">Disconnected since <time dateTime={offlineSince}>{clockTime(offlineSince)}</time></span></div>
  }
  const running = status.state.s === 'working' || status.state.s === 'stopping'
  const since = running && status.since ? clockTime(status.since) : ''
  if (!since && !tokens) return null
  return (
    <div className="statusbar">
      {tokens}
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
