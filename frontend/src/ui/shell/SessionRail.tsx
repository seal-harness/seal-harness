import { useEffect, useLayoutEffect, useRef, useState, type CSSProperties, type MouseEvent, type ReactNode, type WheelEvent } from 'react'
import { AppLink } from '../kit/AppLink'
import { groupSessions, sessionKind, type SessionKind } from '../../core/sessions/list'
import { applyMarks, createMarkRegistry, MARK_LABELS, type MarkRegistry } from '../../core/sessions/mark'
import { setMark } from '../../core/api/sessions'
import { CHOSEN_MARKS, ON_HOLD_MARKS, SessionMarkMenu } from './SessionMarkMenu'
import type { ApiError } from '../../core/api/client'
import { createRowFields, rowParts, type RowField } from '../../core/sessions/rowFields'
import type { Store } from '../../core/store'
import { formatAge } from '../../core/time'
import { clockTime } from '../../core/transcript/messages'
import { sessionTitle, type Lists, type OpenTab, type SessionInfo, type SessionMark } from '../../core/wire/session'
import { ChevronDown, ChevronRight, IdleDot, Question } from '../kit/icons'
import type { Unread } from '../../core/sessions/unread'
import { usePorts, useStore } from '../bind/core'
import { RowFieldsChooser } from './RowFieldsChooser'
import { HarnessGroup } from '../harness/HarnessGroup'
import { harnessTabs, sessionTab } from '../../core/harness/tabs'
import { TabBadge } from '../harness/ChatAddress'
import { useLayout } from './layout'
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

/**
 * One session row. A wrapper with TWO real links to the same place, the same
 * URL and one navigation behaviour, so the mark control can live inside it: a
 * `<button>` inside an `<a>` is invalid and a click on it would navigate.
 *
 * The control sits immediately to the RIGHT of the age — in the age's own line.
 * Both live in the nested `srow-end-top` row, so they share a baseline and are
 * one column gap apart on every row, whatever width the marks column below
 * takes. (The operator moved it here from the left of the age.)
 *
 * `srow-end` is `tabIndex={-1}` but NOT `aria-hidden`: hiding it would delete
 * the reply count (`aria-label="3 new replies"`) and the tab badge
 * (`role="img"`) from the accessibility tree.
 */
function SessionRow({ s, kind, active, unread, count, fields, now, tab, marks, pending, onChoose }: {
  s: SessionInfo; kind: Kind; active: boolean; unread: boolean; count: number; fields: readonly RowField[]; now: number; tab: OpenTab | undefined
  /** The marks this row's control offers; undefined on a row that carries no control (Recent). */
  marks: readonly SessionMark[] | undefined
  pending: SessionMark | null
  onChoose: (mark: SessionMark) => void
}) {
  const title = sessionTitle(s)
  return (
    <div
      className={active ? 'srow is-active' : 'srow'}
      data-session-id={s.id}
      aria-current={active ? 'page' : undefined}
    >
      <AppLink to={{ page: 'session', id: s.id }} className="srow-main">
        {kind === 'needs-you'
          ? <span className="srow-icon acc" role="img" aria-label="Needs you"><Question /></span>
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
      </AppLink>
      <AppLink to={{ page: 'session', id: s.id }} className="srow-end" tabIndex={-1}>
        <span className="srow-end-top">
          <span className="srow-age">{formatAge(now, s.lastActive)}</span>
          {marks ? <SessionMarkMenu title={title} pending={pending} onChoose={onChoose} marks={marks} /> : null}
        </span>
        <span className="srow-marks">
          {s.mark !== 'active' && s.mark !== 'on_hold'
            ? <span className="srow-mark-pill">{MARK_LABELS[s.mark]}</span>
            : null}
          {unread && count > 0 ? <span className="srow-count" aria-label={count === 1 ? '1 new reply' : `${count} new replies`}>{count}</span> : null}
          <TabBadge tab={tab} />
        </span>
      </AppLink>
    </div>
  )
}

type RowLook = {
  activeId?: string; unread: (s: SessionInfo) => boolean; counts: Readonly<Record<string, number>>; fields: readonly RowField[]; now: number
  /** The tab a session is in, for its character. */
  tabOf: (s: SessionInfo) => OpenTab | undefined
  /** The mark in flight for a session, or null. */
  pending: (id: string) => SessionMark | null
  choose: (id: string, mark: SessionMark) => void
}

function Group({ label, rows, kind, look, collapsible, open, onToggle, marks }: {
  label: string; rows: SessionInfo[]; kind: (s: SessionInfo) => Kind; look: RowLook
  /** On hold has a button heading; the rest are plain. */
  collapsible?: boolean
  open?: boolean
  onToggle?: () => void
  /** The marks the section's rows carry a control for; absent on a section whose rows carry none. */
  marks?: readonly SessionMark[]
}) {
  if (rows.length === 0) return null
  // Every heading is a focus target, so the collapsed-section focus fallback
  // lands on it rather than dropping focus to document.body.
  const head = collapsible
    ? <button type="button" className="rail-group" aria-expanded={open} tabIndex={-1} onClick={onToggle}>
        {open ? <ChevronDown /> : <ChevronRight />}<span>{label}</span><span>{rows.length}</span>
      </button>
    : <div className="rail-group" tabIndex={-1}><span>{label}</span><span>{rows.length}</span></div>
  return (
    <>
      {head}
      {!collapsible || open ? rows.map((s) => (
        <SessionRow key={s.id} s={s} kind={kind(s)} active={s.id === look.activeId} unread={s.id !== look.activeId && look.unread(s)}
          count={look.counts[s.id] ?? 0} fields={look.fields} now={look.now} tab={look.tabOf(s)}
          marks={marks} pending={look.pending(s.id)} onChoose={(m) => look.choose(s.id, m)} />
      )) : null}
    </>
  )
}

const Plus = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" aria-hidden="true"><path d="M8 3 V13 M3 8 H13" /></svg>
)

/** Opens the page every session starts from. */
function NewSessionButton({ current }: { current: boolean }) {
  return (
    <AppLink
      to={{ page: 'start' }}
      className={current ? 'btn btn-sm is-current' : 'btn btn-sm'}
      aria-current={current ? 'page' : undefined}
      style={{ margin: '0 0 4px' }}
    >
      <Plus />New session
    </AppLink>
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

/** Why a mark change did not happen, in words a person can act on. */
function reasonText(error: ApiError): string {
  if (error.kind === 'unknown') return 'the answer was lost, so it is not known whether the change happened'
  if (error.kind === 'failed') return 'Seal could not be reached'
  return error.message || 'Seal refused the change'
}

function RailList({ lists, unread: record, counts: countStore, activeId, starting = false, now, fields: fieldStore, style, harnessIndex, shownAsOf }: RailProps & {
  fields: ReturnType<typeof createRowFields>; style?: CSSProperties
}) {
  const ports = usePorts()
  // On hold starts expanded: parking a session must not make it feel lost.
  const [onHoldOpen, setOnHoldOpen] = useState(true)
  // Where focus goes after a choose: the control unmounts with the row, so the
  // intent is held here and applied once the destination row exists.
  const [focusIntent, setFocusIntent] = useState<{ id: string; to: SessionMark } | null>(null)
  // Why the last mark change did not happen. Text only: the requirements ask
  // that the person be told, and retrying is choosing the mark again.
  const [notice, setNotice] = useState<string | null>(null)
  // Where the list was scrolled to when a mark was chosen. A row moving to
  // another section is no reason for the rail to move: the position is put back
  // after the re-render (see the layout effect), and a mark that shortens the
  // list can only shorten how far it may scroll, never the other way.
  const keptScroll = useRef<number | null>(null)
  // Created once: the registry is a mutable map, not a value React re-renders.
  const [marks] = useState<MarkRegistry>(() => createMarkRegistry((id) => (m) => setMark(ports, id, m)))
  const root = useRef<HTMLElement>(null)
  const scroller = useRef<HTMLDivElement>(null)
  useStore(record)
  const counts = useStore(countStore ?? EMPTY_STORE)
  const fields = useStore(fieldStore)
  const shownLists = lists ? applyMarks(lists, marks) : undefined
  const look: RowLook = {
    activeId, unread: (s) => record.isUnread(s), counts, fields, now,
    tabOf: (s) => (shownLists ? sessionTab(shownLists, s.id) : undefined),
    pending: (id) => { const st = marks.store(id).get(); return st.phase === 'pending' ? st.to : null },
    choose: (id, mark) => {
      setNotice(null)
      // The row moves as soon as the store is pending (createMark.shown), so
      // remember where focus should land before the control unmounts. This is
      // DOM focus, not the page: a mark never navigates (see `appLink`), so the
      // session someone was reading stays open and only the keyboard position
      // moves. It must move somewhere — the control unmounts with the row, and
      // focus left unpinned falls to `document.body` (design §6.2).
      setFocusIntent({ id, to: mark })
      keptScroll.current = scroller.current?.scrollTop ?? null
      void marks.set(id, mark).then((state) => {
        if (state.phase === 'refused' || state.phase === 'failed' || state.phase === 'unknown') {
          setFocusIntent(null)
          setNotice(`Could not set ${MARK_LABELS[mark]}: ${reasonText(state.error)}`)
        }
      })
    },
  }
  // Focus follows the row: it is the only success feedback, since messaging is
  // failure-only. Applied after the re-render, when the destination row exists.
  useLayoutEffect(() => {
    if (!focusIntent || !root.current) return
    // Focus never scrolls: it follows the row wherever the row went, including
    // off the visible part of the list (design §6.2), and the list stays put.
    const options = { preventScroll: true }
    const row = root.current.querySelector<HTMLElement>(`[data-session-id="${CSS.escape(focusIntent.id)}"] .srow-main`)
    if (row) { row.focus(options); setFocusIntent(null); return }
    // The destination section is collapsed, so the row has no box: its heading
    // is the fallback (every heading is a focus target).
    const label = focusIntent.to === 'on_hold' ? 'On hold' : 'Recent'
    const head = [...root.current.querySelectorAll<HTMLElement>('.rail-group')]
      .find((h) => h.textContent?.startsWith(label))
    if (head) { head.focus(options); setFocusIntent(null) }
  })
  // The mark moved the row and may have moved every row after it, and the
  // browser may have adjusted the scroll while that happened. Put the list back
  // where the person left it; a list that got shorter only clamps to its end.
  useLayoutEffect(() => {
    const list = scroller.current
    const kept = keptScroll.current
    if (!list || kept === null) return
    keptScroll.current = null
    const end = Math.max(0, list.scrollHeight - list.clientHeight)
    const top = Math.min(kept, end)
    if (list.scrollTop !== top) list.scrollTop = top
  })
  if (!shownLists) return <nav className="rail" aria-label="Sessions" style={style}><NewSessionButton current={starting} /></nav>
  const g = groupSessions(shownLists, (s) => record.isUnread(s))
  const none = g.active.length + g.onHold.length + g.idle.length + harnessTabs(shownLists).length === 0
  const kindOf = (s: SessionInfo) => sessionKind(shownLists, s.id)
  const idle = () => 'idle' as const
  // Only the sessions scroll; the wheel over New session below them scrolls them too.
  const wheel = (e: WheelEvent) => {
    const list = scroller.current
    if (!list || !(e.target instanceof Node) || list.contains(e.target) || (e.target instanceof Element && e.target.closest('.row-fields-panel'))) return
    list.scrollTop += e.deltaMode === 1 ? e.deltaY * 16 : e.deltaY
  }
  return (
    <nav className="rail" aria-label="Sessions" style={style} onWheel={wheel} ref={root}>
      <NewSessionButton current={starting} />
      {shownAsOf ? <p className="t-meta rail-asof">Shown as of {clockTime(shownAsOf)}. Updates again once live updates are back.</p> : null}
      {/* Outside .rail-scroll on purpose: a notice under a section heading
          scrolls out of view exactly when the returning row is far down a long
          list, which is the case it exists for. It renders only on failure. */}
      {notice ? <p className="t-meta rail-notice" role="status">{notice}</p> : null}
      {none ? (
        <p className="hint" style={{ padding: '12px 8px' }}>No sessions yet. Your sessions appear here, grouped by what needs you.</p>
      ) : (
        <div className="rail-scroll" ref={scroller}>
          <Group label="Active tabs" rows={g.active} kind={kindOf} look={look} marks={CHOSEN_MARKS} />
          <Group label="On hold" rows={g.onHold} kind={kindOf} look={look} marks={ON_HOLD_MARKS}
            collapsible open={onHoldOpen} onToggle={() => setOnHoldOpen((o) => !o)} />
          <HarnessGroup lists={shownLists} activeIndex={harnessIndex} look={look} />
          <Group label="Recent" rows={g.idle} kind={idle} look={look} />
        </div>
      )}
      <div className="rail-foot">
        {none ? null : <RowFieldsChooser fields={fields} onChange={(f) => fieldStore.set(f)} />}
      </div>
    </nav>
  )
}
