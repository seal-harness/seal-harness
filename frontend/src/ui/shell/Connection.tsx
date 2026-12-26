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
