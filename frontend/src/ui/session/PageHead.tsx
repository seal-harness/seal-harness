import { useRef, useState, type Ref } from 'react'
import { createAction } from '../../core/actions/runner'
import { sessionOrigin } from '../../core/sessions/list'
import type { ArchiveState } from '../../core/sessions/archive'
import { stopTurn, type SessionStatus } from '../../core/sessions/status'
import { clockTime } from '../../core/transcript/messages'
import { sessionTitle, type SessionInfo } from '../../core/wire/session'
import { usePorts, useStore } from '../bind/core'
import { archiveProblem } from './ArchivedNotice'
import { ForkedFrom } from './ForkedFrom'
import { StopArchiveDialog } from './StopArchiveDialog'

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

/** Whether the session is archived, and the way to archive it. */
export type ArchiveControl = { archived: boolean; state: ArchiveState; archive(): void }

const Ring = () => <svg width="10" height="10" viewBox="0 0 10 10" fill="none" stroke="currentColor" strokeWidth="1.5" aria-hidden="true"><circle cx="5" cy="5" r="4" /></svg>

export function PageHead({ sessionId, session, original, status, offlineSince = null, onStopped, files, archive }: {
  sessionId: string
  session: SessionInfo | undefined
  /** The session this one was forked from, when the list has it. */
  original?: SessionInfo
  status: SessionStatus
  /** Set while live updates are down: the state shown is the one last seen then, and Stop is not offered. */
  offlineSince?: string | null
  onStopped: (turnId: string | null) => void
  files: FilesToggle
  archive: ArchiveControl
}) {
  const ports = usePorts()
  const [stop] = useState(() => createAction(async () => {
    const r = await stopTurn(ports, sessionId)
    if (r.ok) onStopped(r.value.turn?.turnId ?? null)
    return r
  }))
  const stopping = useStore(stop)
  const [asking, setAsking] = useState(false)
  const archiveButton = useRef<HTMLButtonElement>(null)
  const closeDialog = () => { setAsking(false); archiveButton.current?.focus() }
  // Archived only once Seal took the Stop.
  const stopThenArchive = async () => { if ((await stop.start(undefined)).phase === 'done') archive.archive() }
  const { state, waiting } = status
  const archiving = archive.state.phase === 'pending' && archive.state.to
  const problem = archiveProblem(archive.state)
  const lastSeen = offlineSince ? ` when last seen, ${clockTime(offlineSince)}` : ''
  const running = state.s === 'working' || state.s === 'stopping'
  const pill =
    archive.archived ? <span className="pill"><Ring />Archived</span>
    : offlineSince && (running || waiting > 0) ? <span className="pill pill-warn"><Warn />{waiting > 0 ? 'Waiting for you' : state.s === 'stopping' ? 'Stopping' : 'Working'}{lastSeen}</span>
    : state.s === 'stopping' ? <span className="pill pill-warn"><Warn />Stopping</span>
    : waiting > 0 ? <span className="pill pill-warn"><Warn />Waiting for you</span>
    : state.s === 'working' ? <span className="pill pill-acc"><span className="spin" style={{ width: 12, height: 12 }} />Working</span>
    : state.s === 'failed' ? <span className="pill pill-bad"><Cross />Failed</span>
    : null
  return (
    <div className="page-head">
      <h1 className="t-head clip">{session ? sessionTitle(session) : ' '}</h1>
      {pill}
      {session && <span className="t-meta nowrap">{startedBy(session)}</span>}
      {session?.branchedFrom && <ForkedFrom id={session.branchedFrom} title={original ? sessionTitle(original) : null} />}
      {state.s === 'working' && !offlineSince && (
        <button type="button" className="btn btn-sm btn-danger push" disabled={stopping.phase === 'pending'} onClick={() => void stop.start(undefined)}>
          Stop this turn
        </button>
      )}
      {state.s === 'stopping' && !offlineSince && (
        <button type="button" className="btn btn-sm push" disabled>
          <span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />Stopping…
        </button>
      )}
      <button
        ref={files.buttonRef}
        type="button"
        className={['btn btn-sm', running && !offlineSince ? '' : 'push', files.open ? 'is-current' : ''].filter(Boolean).join(' ')}
        aria-expanded={files.open}
        aria-controls={files.open ? files.panelId : undefined}
        onClick={files.toggle}
      >
        Files{files.open ? <span className="t-meta" aria-hidden="true">open</span> : null}
      </button>
      {!archive.archived && (
        <button ref={archiveButton} type="button" className="btn btn-sm" disabled={archiving} onClick={() => (state.s === 'working' ? setAsking(true) : archive.archive())}>
          {archiving && <span className="spin" aria-hidden="true" style={{ width: 12, height: 12 }} />}
          {archiving ? 'Archiving…' : 'Archive'}
        </button>
      )}
      {problem && <span className="t-meta bad" role="status">{problem}</span>}
      {(stopping.phase === 'refused' || stopping.phase === 'failed' || stopping.phase === 'unknown') && (
        <span className="t-meta bad" role="status">{stopping.error.message}</span>
      )}
      {asking && (
        <StopArchiveDialog
          title={session ? sessionTitle(session) : 'This session'}
          onCancel={closeDialog}
          onStop={() => { closeDialog(); void stop.start(undefined) }}
          onStopAndArchive={() => { closeDialog(); void stopThenArchive() }}
        />
      )}
    </div>
  )
}
