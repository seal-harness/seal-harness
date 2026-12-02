import { useEffect, useRef, useState, type CSSProperties, type MouseEvent, type ReactNode, type Ref, type WheelEvent } from 'react'
import { format } from '../../core/routes'
import { groupSessions, sessionKind, type SessionKind } from '../../core/sessions/list'
import { createRowFields, rowParts, type RowField } from '../../core/sessions/rowFields'
import type { Store } from '../../core/store'
import { formatAge } from '../../core/time'
import { clockTime } from '../../core/transcript/messages'
import { sessionTitle, type Lists, type OpenTab, type SessionInfo } from '../../core/wire/session'
import { ChevronDown, ChevronRight, IdleDot, WarnTriangle } from '../kit/icons'
import type { Unread } from '../../core/sessions/unread'
import { usePorts, useStore } from '../bind/core'
import { RowFieldsChooser } from './RowFieldsChooser'
import { HarnessGroup } from '../harness/HarnessGroup'
import { harnessTabs, sessionTab } from '../../core/harness/tabs'
import { TabBadge } from '../harness/ChatAddress'
import { useLayout } from './layout'
import { navigate } from './router'
import { useSessionKeys } from './useSessionKeys'

const FailedCross = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}><path d="M4 4 L12 12 M12 4 L4 12" /></svg>
)

type Kind = SessionKind

const UnreadDot = () => (
  <svg width="8" height="8" viewBox="0 0 8 8" fill="currentColor" aria-hidden="true"><circle cx="4" cy="4" r="4" /></svg>
)

/** The row's second line: the chosen facts, each with its full form as a tooltip where it is shortened. */
function RowLine({ s, fields }: { s: SessionInfo; fields: readonly RowField[] }) {
  const parts = rowParts(s, fields)
  if (parts.length === 0) return null
  return (
    <span className="srow-sub" style={{ display: 'block' }}>
      {parts.map((p, i) => (
        <span key={p.field}>{i > 0 ? ' · ' : ''}<span title={p.title}>{p.text}</span></span>
      ))}
    </span>
  )
}

function SessionRow({ s, kind, active, unread, count, fields, now, tab }: {
  s: SessionInfo; kind: Kind; active: boolean; unread: boolean; count: number; fields: readonly RowField[]; now: number; tab: OpenTab | undefined
}) {
  const title = sessionTitle(s)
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
        <span className="srow-title" style={{ display: 'block' }} title={title}>{title}</span>
        <RowLine s={s} fields={fields} />
      </span>
      <span className="srow-end">
        <span className="srow-age">{formatAge(now, s.lastActive)}</span>
        <span className="srow-marks">
          {unread && count > 0 ? <span className="srow-count" aria-label={count === 1 ? '1 new reply' : `${count} new replies`}>{count}</span> : null}
          <TabBadge tab={tab} />
        </span>
      </span>
    </a>
  )
}

type RowLook = {
  activeId?: string; unread: (s: SessionInfo) => boolean; counts: Readonly<Record<string, number>>; fields: readonly RowField[]; now: number
  /** The tab a session is in, for its character. */
  tabOf: (s: SessionInfo) => OpenTab | undefined
}

function Group({ label, rows, kind, look, headRef }: { label: string; rows: SessionInfo[]; kind: (s: SessionInfo) => Kind; look: RowLook; headRef?: Ref<HTMLDivElement> }) {
  if (rows.length === 0) return null
  return (
    <>
      <div className="rail-group" ref={headRef}><span>{label}</span><span>{rows.length}</span></div>
      {rows.map((s) => (
        <SessionRow key={s.id} s={s} kind={kind(s)} active={s.id === look.activeId} unread={s.id !== look.activeId && look.unread(s)}
          count={look.counts[s.id] ?? 0} fields={look.fields} now={look.now} tab={look.tabOf(s)} />
      ))}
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

const NO_COUNTS: Readonly<Record<string, number>> = {}

type RailProps = {
  lists: Lists | undefined; unread: Unread; counts?: Store<Readonly<Record<string, number>>>; activeId?: string; starting?: boolean; now: number
  /** The harness whose page is open. */
  harnessIndex?: number
  /** While live updates are down: when the list was last current, as an ISO time. */
  shownAsOf?: string | null
}

/** The session list on every app screen; in a narrow window it opens over the page from the top bar. */
export function SessionRail(props: RailProps) {
  const layout = useLayout()
  const ports = usePorts()
  // Here, so the narrow list opening and closing doesn't read the choice again.
  const [fields] = useState(() => createRowFields(ports.sharedStore))
  // Here, not in the list: the keys work while the narrow list is closed too.
  useSessionKeys(props.lists, props.activeId, props.unread)
  if (!layout.narrow) return <RailList {...props} fields={fields} />
  if (!layout.railOpen) return null
  return <RailPanel onClose={layout.hideRail}><RailList {...props} fields={fields} style={IN_PANEL} /></RailPanel>
}

const EMPTY_STORE = { get: () => NO_COUNTS, subscribe: () => () => {} }

function RailList({ lists, unread: record, counts: countStore, activeId, starting = false, now, fields: fieldStore, style, harnessIndex, shownAsOf }: RailProps & {
  fields: ReturnType<typeof createRowFields>; style?: CSSProperties
}) {
  const [archivedOpen, setArchivedOpen] = useState(false)
  const scroller = useRef<HTMLDivElement>(null)
  const archivedHead = useRef<HTMLDivElement>(null)
  // Archived opens at the end of the list, out of sight in a long one: bring its heading to the top.
  useEffect(() => {
    if (archivedOpen && scroller.current && archivedHead.current) scroller.current.scrollTop = archivedHead.current.offsetTop
  }, [archivedOpen])
  useStore(record)
  const counts = useStore(countStore ?? EMPTY_STORE)
  const fields = useStore(fieldStore)
  const look: RowLook = { activeId, unread: (s) => record.isUnread(s), counts, fields, now, tabOf: (s) => (lists ? sessionTab(lists, s.id) : undefined) }
  if (!lists) return <nav className="rail" aria-label="Sessions" style={style}><NewSessionButton current={starting} /></nav>
  const g = groupSessions(lists, (s) => record.isUnread(s))
  const none = g.active.length + g.idle.length + g.archived.length + harnessTabs(lists).length === 0
  const kindOf = (s: SessionInfo) => sessionKind(lists, s.id)
  const idle = () => 'idle' as const
  // Only the sessions scroll; the wheel over New session or the Archived button below them scrolls them too.
  const wheel = (e: WheelEvent) => {
    const list = scroller.current
    if (!list || !(e.target instanceof Node) || list.contains(e.target) || (e.target instanceof Element && e.target.closest('.row-fields-panel'))) return
    list.scrollTop += e.deltaMode === 1 ? e.deltaY * 16 : e.deltaY
  }
  return (
    <nav className="rail" aria-label="Sessions" style={style} onWheel={wheel}>
      <NewSessionButton current={starting} />
      {shownAsOf ? <p className="t-meta rail-asof">Shown as of {clockTime(shownAsOf)}. Updates again once live updates are back.</p> : null}
      {none ? (
        <p className="hint" style={{ padding: '12px 8px' }}>No sessions yet. Your sessions appear here, grouped by what needs you.</p>
      ) : (
        <div className="rail-scroll" ref={scroller}>
          <Group label="Active tabs" rows={g.active} kind={kindOf} look={look} />
          <HarnessGroup lists={lists} activeIndex={harnessIndex} look={look} />
          <Group label="Idle" rows={g.idle} kind={idle} look={look} />
          {archivedOpen && <Group label="Archived" rows={g.archived} kind={idle} look={look} headRef={archivedHead} />}
        </div>
      )}
      <div className="rail-foot">
        {g.archived.length > 0 && (
          <button
            type="button"
            className="srow"
            style={{ color: 'var(--muted)' }}
            aria-expanded={archivedOpen}
            onClick={() => setArchivedOpen((o) => !o)}
          >
            <span className="srow-icon">{archivedOpen ? <ChevronDown /> : <ChevronRight />}</span>
            <span className="grow">Archived ({g.archived.length})</span>
          </button>
        )}
        {none ? null : <RowFieldsChooser fields={fields} onChange={(f) => fieldStore.set(f)} />}
      </div>
    </nav>
  )
}
