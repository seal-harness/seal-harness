import { useEffect, useRef, useState, type CSSProperties, type MouseEvent, type ReactNode } from 'react'
import { format } from '../../core/routes'
import { groupSessions, sessionOrigin } from '../../core/sessions/list'
import { formatAge } from '../../core/time'
import { sessionTitle, type Lists, type SessionInfo } from '../../core/wire/session'
import { ChevronDown, ChevronRight, IdleDot, WarnTriangle } from '../kit/icons'
import type { Unread } from '../../core/sessions/unread'
import { useStore } from '../bind/core'
import { HarnessGroup } from '../harness/HarnessGroup'
import { harnessTabs } from '../../core/harness/tabs'
import { useLayout } from './layout'
import { navigate } from './router'
import { useSessionKeys } from './useSessionKeys'

const FailedCross = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}><path d="M4 4 L12 12 M12 4 L4 12" /></svg>
)

type Kind = 'needs-you' | 'working' | 'failed' | 'idle'

const UnreadDot = () => (
  <svg width="8" height="8" viewBox="0 0 8 8" fill="currentColor" aria-hidden="true"><circle cx="4" cy="4" r="4" /></svg>
)

function SessionRow({ s, kind, active, unread, now }: { s: SessionInfo; kind: Kind; active: boolean; unread: boolean; now: number }) {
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
        : kind === 'failed'
        ? <span className="srow-icon bad" role="img" aria-label="Failed"><FailedCross /></span>
        : unread
        ? <span className="srow-icon acc" role="img" aria-label="Idle, unread"><UnreadDot /></span>
        : <span className="srow-icon faint" role="img" aria-label="Idle"><IdleDot /></span>}
      <span className="grow">
        <span className="srow-title" style={{ display: 'block' }}>{sessionTitle(s)}</span>
        <span className="srow-sub" style={{ display: 'block' }}>{sessionOrigin(s)}</span>
      </span>
      <span className="srow-age">{formatAge(now, s.lastActive)}</span>
    </a>
  )
}

function Group({ label, rows, kind, activeId, unread, now }: {
  label: string; rows: SessionInfo[]; kind: Kind; activeId?: string; unread: (s: SessionInfo) => boolean; now: number
}) {
  if (rows.length === 0) return null
  return (
    <>
      <div className="rail-group"><span>{label}</span><span>{rows.length}</span></div>
      {rows.map((s) => <SessionRow key={s.id} s={s} kind={kind} active={s.id === activeId} unread={s.id !== activeId && unread(s)} now={now} />)}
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

// The dialog covers the window; the scrim and the panel inside it carry the design's look.
const COVER = { position: 'fixed', inset: 0, width: '100%', height: '100%', maxWidth: 'none', maxHeight: 'none', margin: 0, padding: 0, border: 0, background: 'transparent' } as const
const SCRIM = { alignItems: 'stretch', justifyContent: 'flex-start' } as const
const PANEL = { width: 320, maxWidth: '100%', display: 'flex', flexDirection: 'column', background: 'var(--surface)' } as const
const IN_PANEL = { width: '100%', flex: 1, minHeight: 0, borderRight: 'none' } as const

const Close = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}><path d="M4 4 L12 12 M12 4 L4 12" /></svg>
)

/** The session list over the page in a narrow window: Esc, the close button or a click beside it closes it. */
function RailPanel({ onClose, children }: { onClose: () => void; children: ReactNode }) {
  const ref = useRef<HTMLDialogElement>(null)
  const close = useRef<HTMLButtonElement>(null)
  // Where focus was before the panel opened; it goes back there once the panel is gone.
  const before = useRef(document.activeElement)
  useEffect(() => {
    const d = ref.current
    const back = before.current
    if (d && !d.open) {
      if (typeof d.showModal === 'function') d.showModal()
      else d.setAttribute('open', '')
    }
    close.current?.focus()
    return () => { if (back instanceof HTMLElement && back.isConnected) back.focus() }
  }, [])
  const beside = (e: MouseEvent<HTMLDialogElement>) => {
    // A click beside the panel, or on a link in it (even to the page already open).
    if (e.target instanceof Element && (e.target.classList.contains('scrim') || e.target.closest('a'))) onClose()
  }
  return (
    <dialog ref={ref} aria-label="Session list" style={COVER} onClick={beside} onCancel={(e) => { e.preventDefault(); onClose() }}>
      <div className="scrim" style={SCRIM}>
        <div style={PANEL}>
          <div className="list-head">
            <h2 className="t-label grow">Sessions</h2>
            <button ref={close} type="button" className="icon-btn" aria-label="Close session list" onClick={onClose}><Close /></button>
          </div>
          {children}
        </div>
      </div>
    </dialog>
  )
}

/** The session list on every app screen; in a narrow window it opens over the page from the top bar. */
export function SessionRail(props: {
  lists: Lists | undefined; unread: Unread; activeId?: string; starting?: boolean; now: number
  /** The harness whose page is open. */
  harnessIndex?: number
}) {
  const layout = useLayout()
  // Here, not in the list: the keys work while the narrow list is closed too.
  useSessionKeys(props.lists, props.activeId)
  if (!layout.narrow) return <RailList {...props} />
  if (!layout.railOpen) return null
  return <RailPanel onClose={layout.hideRail}><RailList {...props} style={IN_PANEL} /></RailPanel>
}

function RailList({ lists, unread: record, activeId, starting = false, now, style, harnessIndex }: {
  lists: Lists | undefined; unread: Unread; activeId?: string; starting?: boolean; now: number; style?: CSSProperties; harnessIndex?: number
}) {
  const [archivedOpen, setArchivedOpen] = useState(false)
  useStore(record)
  const unread = (s: SessionInfo) => record.isUnread(s)
  if (!lists) return <nav className="rail" aria-label="Sessions" style={style}><NewSessionButton current={starting} /></nav>
  const g = groupSessions(lists)
  const none = g.needsYou.length + g.working.length + g.failed.length + g.idle.length + g.archived.length + harnessTabs(lists).length === 0
  return (
    <nav className="rail" aria-label="Sessions" style={style}>
      <NewSessionButton current={starting} />
      {none ? (
        <p className="hint" style={{ padding: '12px 8px' }}>No sessions yet. Your sessions appear here, grouped by what needs you.</p>
      ) : (
        <div className="rail-scroll">
          <Group label="Needs you" rows={g.needsYou} kind="needs-you" activeId={activeId} unread={unread} now={now} />
          <Group label="Working" rows={g.working} kind="working" activeId={activeId} unread={unread} now={now} />
          <Group label="Failed" rows={g.failed} kind="failed" activeId={activeId} unread={unread} now={now} />
          <HarnessGroup lists={lists} activeIndex={harnessIndex} />
          <Group label="Idle" rows={g.idle} kind="idle" activeId={activeId} unread={unread} now={now} />
          {archivedOpen && <Group label="Archived" rows={g.archived} kind="idle" activeId={activeId} unread={unread} now={now} />}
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
