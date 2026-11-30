import { useState } from 'react'
import { format } from '../../core/routes'
import { groupSessions, sessionOrigin } from '../../core/sessions/list'
import { formatAge } from '../../core/time'
import { sessionTitle, type Lists, type SessionInfo } from '../../core/wire/session'
import { ChevronDown, ChevronRight, IdleDot, WarnTriangle } from '../kit/icons'
import { navigate } from './router'

type Kind = 'needs-you' | 'working' | 'idle'

function SessionRow({ s, kind, active, now }: { s: SessionInfo; kind: Kind; active: boolean; now: number }) {
  return (
    <a
      href={format({ page: 'session', id: s.id })}
      className={active ? 'srow is-active' : 'srow'}
      aria-current={active ? 'page' : undefined}
      onClick={(e) => { e.preventDefault(); navigate({ page: 'session', id: s.id }) }}
    >
      {kind === 'needs-you'
        ? <span className="srow-icon warn" role="img" aria-label="Needs you"><WarnTriangle /></span>
        : kind === 'working'
        ? <span className="srow-icon" role="img" aria-label="Working"><span className="spin" style={{ width: 12, height: 12 }} /></span>
        : <span className="srow-icon faint" role="img" aria-label="Idle"><IdleDot /></span>}
      <span className="grow">
        <span className="srow-title" style={{ display: 'block' }}>{sessionTitle(s)}</span>
        <span className="srow-sub" style={{ display: 'block' }}>{sessionOrigin(s)}</span>
      </span>
      <span className="srow-age">{formatAge(now, s.lastActive)}</span>
    </a>
  )
}

function Group({ label, rows, kind, activeId, now }: {
  label: string; rows: SessionInfo[]; kind: Kind; activeId?: string; now: number
}) {
  if (rows.length === 0) return null
  return (
    <>
      <div className="rail-group"><span>{label}</span><span>{rows.length}</span></div>
      {rows.map((s) => <SessionRow key={s.id} s={s} kind={kind} active={s.id === activeId} now={now} />)}
    </>
  )
}

const Plus = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" aria-hidden="true"><path d="M8 3 V13 M3 8 H13" /></svg>
)

/** Opens the page every session starts from. */
function NewSessionButton({ current }: { current: boolean }) {
  return (
    <a
      href={format({ page: 'start' })}
      className={current ? 'btn btn-sm is-current' : 'btn btn-sm'}
      aria-current={current ? 'page' : undefined}
      style={{ margin: '0 0 4px' }}
      onClick={(e) => { e.preventDefault(); navigate({ page: 'start' }) }}
    >
      <Plus />New session
    </a>
  )
}

/** The session list on every app screen. */
export function SessionRail({ lists, activeId, starting = false, now }: {
  lists: Lists | undefined; activeId?: string; starting?: boolean; now: number
}) {
  const [archivedOpen, setArchivedOpen] = useState(false)
  if (!lists) return <nav className="rail" aria-label="Sessions"><NewSessionButton current={starting} /></nav>
  const g = groupSessions(lists)
  const none = g.needsYou.length + g.working.length + g.idle.length + g.archived.length === 0
  return (
    <nav className="rail" aria-label="Sessions">
      <NewSessionButton current={starting} />
      {none ? (
        <p className="hint" style={{ padding: '12px 8px' }}>No sessions yet. Your sessions appear here, grouped by what needs you.</p>
      ) : (
        <div className="rail-scroll">
          <Group label="Needs you" rows={g.needsYou} kind="needs-you" activeId={activeId} now={now} />
          <Group label="Working" rows={g.working} kind="working" activeId={activeId} now={now} />
          <Group label="Idle" rows={g.idle} kind="idle" activeId={activeId} now={now} />
          {archivedOpen && <Group label="Archived" rows={g.archived} kind="idle" activeId={activeId} now={now} />}
        </div>
      )}
      {g.archived.length > 0 && (
        <button
          type="button"
          className="srow"
          style={{ marginTop: 'auto', color: 'var(--muted)' }}
          aria-expanded={archivedOpen}
          onClick={() => setArchivedOpen((o) => !o)}
        >
          <span className="srow-icon">{archivedOpen ? <ChevronDown /> : <ChevronRight />}</span>
          <span className="grow">Archived ({g.archived.length})</span>
        </button>
      )}
    </nav>
  )
}
