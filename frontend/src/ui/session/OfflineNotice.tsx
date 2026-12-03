import { useRef } from 'react'
import { clockTime } from '../../core/transcript/messages'
import { usePorts } from '../bind/core'
import { useLive } from '../bind/live'
import { useConnection } from '../shell/Connection'

/** When this page last had live updates, as an ISO time; null while they arrive. */
export function useOfflineSince(): string | null {
  const ports = usePorts()
  const c = useConnection()
  const offline = c.s === 'reconnecting' || c.s === 'closed'
  const since = useRef<string | null>(null)
  if (!offline) since.current = null
  else if (since.current === null) since.current = new Date(ports.clock.now()).toISOString()
  return since.current
}

/**
 * Says what still works while live updates are down, with a way to try again now.
 * It claims nothing about the agent: Seal itself may be the part that can't be reached.
 */
export function OfflineNotice({ since }: { since: string }) {
  const live = useLive()
  const c = useConnection()
  return (
    <div className="notice" role="status">
      <span className="spin" aria-hidden="true" style={{ marginTop: 4 }} />
      <div className="grow col-4">
        <span className="t-label">Live updates are disconnected. Reconnecting…</span>
        <span className="muted"><span className="strong">Still works:</span> reading this session and typing. Your draft is kept in this browser tab.</span>
        <span className="muted"><span className="strong">Does not work:</span> new messages and steps do not appear until reconnected, and you cannot send.</span>
        <span className="t-meta">Lost at {clockTime(since)}{c.s === 'reconnecting' ? ` · attempt ${c.attempt}` : ''}</span>
      </div>
      <button type="button" className="btn btn-sm" onClick={() => live.reconnectNow()}>Reconnect now</button>
    </div>
  )
}

/** Under the transcript while live updates are down: what is shown may be out of date. */
export function ShownAsOf({ since, agent }: { since: string; agent: string }) {
  return (
    <div className="t-meta" style={{ margin: '0 32px 12px', maxWidth: 720, flexShrink: 0 }}>
      Shown as of {clockTime(since)}. This may be out of date. Anything {agent} has done since then will appear here once live updates are back.
    </div>
  )
}
