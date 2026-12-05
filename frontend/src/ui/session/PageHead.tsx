import { useEffect, useRef, useState, type Ref } from 'react'
import { createAction } from '../../core/actions/runner'
import { setDescription } from '../../core/api/sessions'
import { startedText } from '../../core/sessions/list'
import { stopTurn, type SessionStatus } from '../../core/sessions/status'
import { titleChange } from '../../core/sessions/title'
import { clockTime } from '../../core/transcript/messages'
import { sessionTitle, type OpenTab, type SessionInfo } from '../../core/wire/session'
import { ChatAddress } from '../harness/ChatAddress'
import { usePorts, useStore } from '../bind/core'
import { copyText } from '../platform/clipboard'
import { Question } from '../kit/icons'
import { ForkedFrom } from './ForkedFrom'
import { ParkingMenu } from '../kit/ParkingMenu'
import { PARKING_LABELS, type Parking } from '../../core/sessions/parking'
import type { ParkingStatus } from '../../core/wire/session'

const Warn = () => <svg width="12" height="12" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M8 1.5 L15 14 H1 Z" /></svg>
const Cross = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" aria-hidden="true"><path d="M4 4 L12 12 M12 4 L4 12" /></svg>
)

export type FilesToggle = { open: boolean; panelId: string; buttonRef: Ref<HTMLButtonElement>; toggle(): void }

/**
 * The session's title. Its pencil edits the title the person gives it:
 * Enter or leaving the field saves, Esc cancels, and an empty title clears
 * it so Seal names the session again.
 */
function Title({ sessionId, session }: { sessionId: string; session: SessionInfo | undefined }) {
  const ports = usePorts()
  const [editing, setEditing] = useState(false)
  const [typed, setTyped] = useState('')
  const input = useRef<HTMLInputElement>(null)
  const button = useRef<HTMLButtonElement>(null)
  const [save] = useState(() => createAction((description: string | null) => setDescription(ports, sessionId, description)))
  const saving = useStore(save)
  useEffect(() => { if (editing) { input.current?.focus(); input.current?.select() } }, [editing])
  if (!session) return <h1 className="t-head clip">{' '}</h1>
  const current = session.description
  const commit = () => {
    if (!editing) return
    setEditing(false)
    const change = titleChange(typed, current)
    if (change) void save.start(change.description)
  }
  const cancel = () => { setEditing(false); button.current?.focus() }
  const startEditing = () => { setTyped(current ?? ''); setEditing(true); save.reset() }
  if (editing) {
    return (
      <input
        ref={input}
        className="input t-head"
        style={{ minWidth: 0, flex: '1 1 240px', maxWidth: 480 }}
        aria-label="Session title"
        placeholder={sessionTitle({ ...session, description: null })}
        value={typed}
        onChange={(e) => setTyped(e.target.value)}
        onBlur={commit}
        onKeyDown={(e) => {
          if (e.key === 'Enter') { e.preventDefault(); commit(); button.current?.focus() }
          else if (e.key === 'Escape') { e.preventDefault(); cancel() }
        }}
      />
    )
  }
  return (
    <>
      <h1 className="t-head" style={{ display: 'flex', alignItems: 'center', minWidth: 0 }}>
        <span className="clip" title={`${sessionTitle(session)}\n${startedText(session)}`}>{sessionTitle(session)}</span>
        <button ref={button} type="button" className="btn-quiet title-pencil" aria-label="Rename session" title="Rename this session" onClick={startEditing}>
          <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M11 2 L14 5 L5 14 L2 14 L2 11 Z" /></svg>
        </button>
      </h1>
      {saving.phase === 'pending' && <span className="spin" aria-label="Saving the title" style={{ width: 12, height: 12 }} />}
      {(saving.phase === 'refused' || saving.phase === 'failed' || saving.phase === 'unknown') && (
        <span className="t-meta bad" role="status">The title was not saved. {saving.error.message}</span>
      )}
    </>
  )
}

/** Copies the session's id, and says so for a moment. */
function CopyId({ sessionId }: { sessionId: string }) {
  const ports = usePorts()
  const [copied, setCopied] = useState<boolean | null>(null)
  useEffect(() => (copied === null ? undefined : ports.clock.setTimer(2000, () => setCopied(null))), [copied, ports])
  return (
    <button type="button" className="btn btn-sm" title={sessionId} onClick={() => void copyText(sessionId).then(setCopied)}>
      {copied === true ? 'Copied' : copied === false ? "Couldn't copy" : 'Copy ID'}
    </button>
  )
}

export function PageHead({ sessionId, session, original, status, offlineSince = null, onStopped, files, statusControl, tab }: {
  sessionId: string
  session: SessionInfo | undefined
  /** The tab the session is in, if any: a chat channel reaches it by its character. */
  tab?: OpenTab
  /** The session this one was forked from, when the list has it. */
  original?: SessionInfo
  status: SessionStatus
  /** Set while live updates are down: the state shown is the one last seen then, and Stop is not offered. */
  offlineSince?: string | null
  onStopped: (turnId: string | null) => void
  files: FilesToggle
  /** The session's status, and the way to change it. */
  statusControl: { parking: Parking; status: ParkingStatus; session: SessionInfo | undefined }
}) {
  const ports = usePorts()
  const [stop] = useState(() => createAction(async () => {
    const r = await stopTurn(ports, sessionId)
    if (r.ok) onStopped(r.value.turn?.turnId ?? null)
    return r
  }))
  const stopping = useStore(stop)
  const { state, waiting } = status
  const lastSeen = offlineSince ? ` when last seen, ${clockTime(offlineSince)}` : ''
  const running = state.s === 'working' || state.s === 'stopping'
  const pill =
    offlineSince && (running || waiting > 0) ? <span className="pill pill-warn"><Warn />{waiting > 0 ? 'Waiting for you' : state.s === 'stopping' ? 'Stopping' : 'Working'}{lastSeen}</span>
    : state.s === 'stopping' ? <span className="pill pill-warn"><Warn />Stopping</span>
    : waiting > 0 ? <span className="pill pill-acc"><Question />Waiting for you</span>
    : state.s === 'working' ? <span className="pill pill-acc"><span className="spin" style={{ width: 12, height: 12 }} />Working</span>
    : state.s === 'failed' ? <span className="pill pill-bad"><Cross />Failed</span>
    : null
  return (
    <div className="page-head">
      <Title sessionId={sessionId} session={session} />
      {pill}
      <ChatAddress tab={tab} />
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
      <CopyId sessionId={sessionId} />
      {session ? (
        <span className="parking-control">
          <ParkingMenu session={session} status={statusControl.status} parking={statusControl.parking} />
          <span className="t-meta">{PARKING_LABELS[statusControl.status]}</span>
        </span>
      ) : null}
      {(stopping.phase === 'refused' || stopping.phase === 'failed' || stopping.phase === 'unknown') && (
        <span className="t-meta bad" role="status">{stopping.error.message}</span>
      )}
    </div>
  )
}
