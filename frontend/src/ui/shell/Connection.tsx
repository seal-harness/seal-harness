import type { ConnState } from '../../core/connection/socket'
import { useStore } from '../bind/core'
import { useLive } from '../bind/live'

const Check = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
    <path d="M3.5 8.5 L6.5 11.5 L12.5 4.5" />
  </svg>
)

export function useConnection(): ConnState {
  return useStore(useLive().state)
}

/** The top bar's status: whether live updates reach this page, and catching up on what was missed. */
export function ConnectionStatus() {
  const c = useConnection()
  const catchingUp = useStore(useLive().catchingUp)
  if (c.s === 'live' && catchingUp) {
    return <span className="health" role="status"><span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />Catching up…</span>
  }
  if (c.s === 'live') return <span className="health" role="status"><span className="ok" style={{ display: 'flex' }}><Check /></span>Connected</span>
  if (c.s === 'reconnecting' || c.s === 'closed') return <span className="health is-warn" role="status">Reconnecting</span>
  return <span className="health" role="status"><span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />Connecting…</span>
}

/** Says what still works while live updates are down, with a way to try again now. */
export function DisconnectedNotice() {
  const live = useLive()
  const c = useConnection()
  if (c.s !== 'reconnecting' && c.s !== 'closed') return null
  return (
    <div className="notice" role="status">
      <div className="col-4 grow">
        <span className="t-label">Live updates are disconnected. Reconnecting…</span>
        <span><span className="strong">Still works:</span> reading this session and typing. Your draft is kept in this browser tab. The agent may still be working on the server.</span>
        <span><span className="strong">Does not work:</span> new messages and steps do not appear until reconnected.</span>
        {c.s === 'reconnecting' && <span className="t-meta">Attempt {c.attempt}</span>}
      </div>
      <button type="button" className="btn btn-sm" onClick={() => live.reconnectNow()}>Reconnect now</button>
    </div>
  )
}
