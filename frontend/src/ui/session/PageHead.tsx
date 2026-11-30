import { useState, type Ref } from 'react'
import { createAction } from '../../core/actions/runner'
import { sessionOrigin } from '../../core/sessions/list'
import { stopTurn, type SessionStatus } from '../../core/sessions/status'
import { sessionTitle, type SessionInfo } from '../../core/wire/session'
import { usePorts, useStore } from '../bind/core'

const Warn = () => <svg width="12" height="12" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M8 1.5 L15 14 H1 Z" /></svg>
const Cross = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" aria-hidden="true"><path d="M4 4 L12 12 M12 4 L4 12" /></svg>
)

function startedBy(s: SessionInfo): string {
  const origin = sessionOrigin(s).split(' · ')
  const from = origin[0] === 'Web app' ? 'Started in the web app' : 'Started from a chat channel'
  return [from, s.agent, ...origin.slice(1)].filter(Boolean).join(' · ')
}

export type FilesToggle = { open: boolean; panelId: string; buttonRef: Ref<HTMLButtonElement>; toggle(): void }

export function PageHead({ sessionId, session, status, onStopped, files }: {
  sessionId: string
  session: SessionInfo | undefined
  status: SessionStatus
  onStopped: (turnId: string | null) => void
  files: FilesToggle
}) {
  const ports = usePorts()
  const [stop] = useState(() => createAction(async () => {
    const r = await stopTurn(ports, sessionId)
    if (r.ok) onStopped(r.value.turn?.turnId ?? null)
    return r
  }))
  const stopping = useStore(stop)
  const { state, waiting } = status
  const pill =
    state.s === 'stopping' ? <span className="pill pill-warn"><Warn />Stopping</span>
    : waiting > 0 ? <span className="pill pill-warn"><Warn />Waiting for you</span>
    : state.s === 'working' ? <span className="pill pill-acc"><span className="spin" style={{ width: 12, height: 12 }} />Working</span>
    : state.s === 'failed' ? <span className="pill pill-bad"><Cross />Failed</span>
    : null
  return (
    <div className="page-head">
      <h1 className="t-head clip">{session ? sessionTitle(session) : ' '}</h1>
      {pill}
      {session && <span className="t-meta nowrap">{startedBy(session)}</span>}
      {state.s === 'working' && (
        <button type="button" className="btn btn-sm btn-danger push" disabled={stopping.phase === 'pending'} onClick={() => void stop.start(undefined)}>
          Stop this turn
        </button>
      )}
      {state.s === 'stopping' && (
        <button type="button" className="btn btn-sm push" disabled>
          <span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />Stopping…
        </button>
      )}
      <button
        ref={files.buttonRef}
        type="button"
        className={['btn btn-sm', state.s === 'working' || state.s === 'stopping' ? '' : 'push', files.open ? 'is-current' : ''].filter(Boolean).join(' ')}
        aria-expanded={files.open}
        aria-controls={files.open ? files.panelId : undefined}
        onClick={files.toggle}
      >
        Files{files.open ? <span className="t-meta" aria-hidden="true">open</span> : null}
      </button>
      {(stopping.phase === 'refused' || stopping.phase === 'failed' || stopping.phase === 'unknown') && (
        <span className="t-meta bad" role="status">{stopping.error.message}</span>
      )}
    </div>
  )
}
