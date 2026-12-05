import { useEffect, useRef, useState, type CSSProperties, type KeyboardEvent as ReactKeyboardEvent, type MouseEvent, type ReactNode, type Ref, type WheelEvent } from 'react'
import { AppLink } from '../kit/AppLink'
import { groupSessions, sessionKind, visible, type SessionGroups, type SessionKind } from '../../core/sessions/list'
import { createHistoryWindow, HISTORY_WINDOW_LABELS, HISTORY_WINDOWS, type HistoryWindow } from '../../core/sessions/history'
import { createParking, parkingChoices, PARKING_LABELS } from '../../core/sessions/parking'
import { setSessionStatus } from '../../core/api/sessions'
import type { ParkingStatus } from '../../core/wire/session'
import type { ApiError } from '../../core/api/client'
import { createRowFields, rowParts, type RowField } from '../../core/sessions/rowFields'
import type { Store } from '../../core/store'
import { formatAge } from '../../core/time'
import { clockTime } from '../../core/transcript/messages'
import { sessionTitle, type Lists, type OpenTab, type SessionInfo } from '../../core/wire/session'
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
 * One session's status menu.
 *
 * A menu, not a native select: the trigger is a small control that appears on
 * hover, and a native select cannot be styled to do that or sit at the row's
 * right edge without shifting the row.
 *
 * The trigger is a SIBLING of the row's anchor, never inside it: a `<button>`
 * inside an `<a>` is invalid HTML and gives nested interactive content that
 * screen readers and click handling both get wrong. The wrapper carries the
 * hover/focus-within, which is what lets the trigger fade in on hover and still
 * be reachable by keyboard (`opacity: 0` does not remove it from the tab order;
 * `display: none` would).
 *
 * The accessible name carries the session title and the current status, not the
 * status alone: every row would otherwise expose an identically named button and
 * a screen-reader user could not tell which session it belongs to.
 */
function StatusMenu({ s, status, parking }: { s: SessionInfo; status: ParkingStatus; parking: ReturnType<typeof createParking> }) {
  const [open, setOpen] = useState(false)
  const wrap = useRef<HTMLSpanElement>(null)
  const trigger = useRef<HTMLButtonElement>(null)
  const menu = useRef<HTMLDivElement>(null)
  const title = sessionTitle(s)
  const choices = parkingChoices(status)
  // Escape closes without acting and returns focus to the trigger; a press
  // outside closes too. Listeners go on the document because the menu is
  // portaled out of the row, so nothing in the wrapper sees these events.
  useEffect(() => {
    if (!open) return
    const onKey = (e: KeyboardEvent) => { if (e.key === 'Escape') { setOpen(false); trigger.current?.focus() } }
    const onDown = (e: globalThis.MouseEvent) => {
      if (!(e.target instanceof Node)) return
      if (menu.current?.contains(e.target) || trigger.current?.contains(e.target)) return
      setOpen(false)
    }
    document.addEventListener('keydown', onKey)
    document.addEventListener('mousedown', onDown)
    return () => { document.removeEventListener('keydown', onKey); document.removeEventListener('mousedown', onDown) }
  }, [open])
  // The first item takes focus on open, so the arrow keys have somewhere to start.
  useEffect(() => { if (open) menu.current?.querySelector<HTMLButtonElement>('[role="menuitem"]')?.focus() }, [open])
  if (choices.length === 0) return null
  return (
    <span className="srow-wrap-end" ref={wrap}>
      <button
        ref={trigger}
        type="button"
        className="icon-btn srow-parking"
        aria-haspopup="menu"
        aria-expanded={open}
        aria-controls={open ? `parking-${s.id}` : undefined}
        aria-label={`Change status for ${title} (currently ${PARKING_LABELS[status]})`}
        title={`Change status (currently ${PARKING_LABELS[status]})`}
        onClick={() => setOpen((o) => !o)}
      >
        <ChevronDown />
      </button>
      {open ? (
        <div className="parking-menu" role="menu" id={`parking-${s.id}`} ref={menu}>
          {choices.map((to) => (
            // NOT menuitemradio: the current status is filtered out, so a radio
            // group would have no selected radio, which is invalid. A command menu.
            <button
              key={to}
              type="button"
              role="menuitem"
              tabIndex={-1}
              onClick={() => { setOpen(false); void parking.set(s.id, to) }}
            >
              {PARKING_LABELS[to]}
            </button>
          ))}
        </div>
      ) : null}
    </span>
  )
}

function SessionRow({ s, kind, active, unread, count, fields, now, tab, status, parking }: {
  s: SessionInfo; kind: Kind; active: boolean; unread: boolean; count: number; fields: readonly RowField[]; now: number; tab: OpenTab | undefined
  status: ParkingStatus; parking: ReturnType<typeof createParking>
}) {
  const title = sessionTitle(s)
  return (
    <div className="srow-wrap">
      <AppLink
        to={{ page: 'session', id: s.id }}
        className={active ? 'srow is-active' : 'srow'}
        aria-current={active ? 'page' : undefined}
      >
        {kind === 'needs-you'
          ? <span className="srow-icon acc" role="img" aria-label="Needs you"><Question /></span>
          : kind === 'working'
          ? <span className="srow-icon" role="img" aria-label="Working"><span className="spin" style={{ width: 12, height: 12 }} /></span>
          : kind === 'failed'
          ? <span className="srow-icon bad" role="img" aria-label="Failed"><FailedCross /></span>
          : unread
          ? <span className="srow-icon acc" role="img" aria-label="Unread reply"><UnreadDot /></span>
          : <span className="srow-icon faint" role="img" aria-label="No activity"><IdleDot /></span>}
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
      </AppLink>
      <StatusMenu s={s} status={status} parking={parking} />
    </div>
  )
}

type RowLook = {
  activeId?: string; unread: (s: SessionInfo) => boolean; counts: Readonly<Record<string, number>>; fields: readonly RowField[]; now: number
  /** The tab a session is in, for its character. */
  tabOf: (s: SessionInfo) => OpenTab | undefined
  /** The status to show for a row: the optimistic one while a change is in flight. */
  statusOf: (s: SessionInfo) => ParkingStatus
  parking: ReturnType<typeof createParking>
}

function Group({ label, rows, kind, look, headRef }: { label: string; rows: SessionInfo[]; kind: (s: SessionInfo) => Kind; look: RowLook; headRef?: Ref<HTMLDivElement> }) {
  if (rows.length === 0) return null
  return (
    <>
      <div className="rail-group" ref={headRef}><span>{label}</span><span>{rows.length}</span></div>
      {rows.map((s) => (
        <SessionRow key={s.id} s={s} kind={kind(s)} active={s.id === look.activeId} unread={s.id !== look.activeId && look.unread(s)}
          count={look.counts[s.id] ?? 0} fields={look.fields} now={look.now} tab={look.tabOf(s)}
          status={look.statusOf(s)} parking={look.parking} />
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

/**
 * A parked section: a fold header showing the name and count, collapsed unless
 * it is the open one.
 *
 * Reuses the `harness-group` button idiom the Harnesses group already uses: that
 * rule carries width/border/text-align, which a plain `button.rail-group` does
 * not and which a fold header needs to be a full-width click target.
 *
 * Status and turns are orthogonal, so a Done session can be mid-turn and asking
 * a question. A collapsed fold would hide that, defeating "it never hides a
 * session that is waiting for you" — so the header carries the marker and a
 * count, which is the design's stated alternative to opening the fold
 * automatically (an accordion that opened itself would fight the person's
 * choice of which one section is open).
 */
function Fold({ label, rows, open, needsYou, onToggle, kind, look, headRef }: {
  label: string; rows: SessionInfo[]; open: boolean; needsYou: number; onToggle: () => void; kind: (s: SessionInfo) => Kind; look: RowLook
  headRef?: Ref<HTMLButtonElement>
}) {
  if (rows.length === 0) return null
  return (
    <>
      <button type="button" ref={open ? headRef : undefined} className="rail-group harness-group" aria-expanded={open} onClick={onToggle}>
        <span className="grow">{open ? <ChevronDown /> : <ChevronRight />}{label} ({rows.length})</span>
        <span>{needsYou > 0 ? <span className="srow-icon acc" role="img" aria-label={`${needsYou} waiting for you`}><Question /></span> : null}</span>
      </button>
      {open && rows.map((s) => (
        <SessionRow key={s.id} s={s} kind={kind(s)} active={s.id === look.activeId} unread={s.id !== look.activeId && look.unread(s)}
          count={look.counts[s.id] ?? 0} fields={look.fields} now={look.now} tab={look.tabOf(s)}
          status={look.statusOf(s)} parking={look.parking} />
      ))}
    </>
  )
}

/**
 * The history window: one of four, at the foot of the rail.
 *
 * A radiogroup of buttons rather than a native select, because this is a
 * single-of-four choice (the same idiom AppearancePage uses for the theme), and
 * because the chosen one has to read as chosen to a screen reader — `aria-checked`
 * on a `role="radio"` says that, a styled button does not.
 *
 * Never gated on the rail being empty: a window that emptied the rail must not
 * also remove the control that could widen it again.
 */
function HistoryChooser({ choice, onChange }: { choice: HistoryWindow; onChange: (w: HistoryWindow) => void }) {
  const refs = useRef<(HTMLButtonElement | null)[]>([])
  // Right/Left move through the four, as a radio group does; Home/End go to the ends.
  const keys = (e: ReactKeyboardEvent<HTMLButtonElement>) => {
    const at = HISTORY_WINDOWS.indexOf(choice)
    const to = e.key === 'ArrowRight' || e.key === 'ArrowDown' ? (at + 1) % HISTORY_WINDOWS.length
      : e.key === 'ArrowLeft' || e.key === 'ArrowUp' ? (at - 1 + HISTORY_WINDOWS.length) % HISTORY_WINDOWS.length
      : e.key === 'Home' ? 0
      : e.key === 'End' ? HISTORY_WINDOWS.length - 1
      : null
    if (to === null) return
    e.preventDefault()
    const next = HISTORY_WINDOWS[to]!
    onChange(next)
    refs.current[to]?.focus()
  }
  return (
    <div className="history-window" role="radiogroup" aria-label="Show history">
      {HISTORY_WINDOWS.map((w, i) => (
        <button
          key={w}
          ref={(el) => { refs.current[i] = el }}
          type="button"
          role="radio"
          aria-checked={w === choice}
          tabIndex={w === choice ? 0 : -1}
          className={w === choice ? 'history-window-btn is-selected' : 'history-window-btn'}
          onKeyDown={keys}
          onClick={() => onChange(w)}
        >
          {HISTORY_WINDOW_LABELS[w]}
        </button>
      ))}
    </div>
  )
}

/** The sessions with an open tab, which the window never hides: tab presence is on `Lists.tabs`, not on a session. */
function tabbedSessionIds(l: Lists): ReadonlySet<string> {
  return new Set((l.tabs ?? []).flatMap((t) => (t.sessionId === null ? [] : [t.sessionId])))
}

/** Which parked section is open, if any. Only one at a time keeps the rail bounded. */
type OpenSection = 'backlog' | 'done' | 'canceled' | null

/**
 * The rail's two inputs that are not on `Lists`: which parked sections the
 * person has expanded, and the optimistic status map. Both belong here rather
 * than in the core, because they are view state.
 */
type RailModel = {
  /** What the window leaves of the groups: this is what is rendered and what the keys walk. */
  groups: SessionGroups
  /**
   * True when this ACCOUNT has no sessions at all — computed before the window
   * filter, because "this account has none" and "this window has none" are two
   * different states and only the first is allowed to say "No sessions yet".
   */
  none: boolean
  /** True when the window hid everything there was: the rail must say so, not look empty. */
  emptyWindow: boolean
  open: OpenSection
  /** True when a fold's rows are on screen, for the keyboard order. */
  shown: { backlog: boolean; done: boolean; canceled: boolean }
  /** A refusal or failure to report, in the rail's one status line. */
  problem: string | null
}

/** The session list on every app screen; in a narrow window it opens over the page from the top bar. */
export function SessionRail(props: RailProps) {
  const layout = useLayout()
  const ports = usePorts()
  // Here, so the narrow list opening and closing doesn't read the choice again.
  const [fields] = useState(() => createRowFields(ports.sharedStore))
  // The optimistic status store outlives the narrow list opening and closing,
  // so a change in flight is not lost when the panel is dismissed.
  const [parking] = useState(() => createParking((id, to) => setSessionStatus(ports, id, to)))
  // Here, not in RailList: a choice made in the narrow layout must survive the
  // panel closing, exactly as the row-details choice does.
  const [history] = useState(() => createHistoryWindow(ports.sharedStore))
  const choice = useStore(history)
  const [open, setOpen] = useState<OpenSection>(null)
  // Subscribe HERE, not only inside RailList: the model (the groups the row is
  // placed in, and the problem line) is computed from the optimistic store, so
  // the component that computes it must be the one that re-renders. Subscribing
  // lower down left the row in its old section until an unrelated render.
  useStore(parking)
  // The handshake that stops the optimistic value outliving the server's answer:
  // once `sessionStatus` agrees with what we asked for, drop the override, so a
  // later change from another client is not masked forever. Here rather than in
  // RailList, because SessionRail outlives the narrow panel closing — otherwise
  // a change made in the narrow layout would keep overriding the server until
  // the panel was reopened.
  useEffect(() => {
    if (!props.lists) return
    for (const s of props.lists.statusSections?.flatMap((g) => g.sessions) ?? []) {
      if (s.sessionStatus) parking.listed(s.id, s.sessionStatus)
    }
  }, [props.lists, parking])
  const model = props.lists ? railModel(props, parking, open, choice) : null
  // Here, not in the list: the keys work while the narrow list is closed too.
  // The same view model the rail renders — ALREADY narrowed by the window — so
  // Alt-↓ walks exactly what is on screen.
  useSessionKeys(model?.groups ?? null, props.activeId, model?.shown)
  if (!layout.narrow) return <RailList {...props} fields={fields} parking={parking} open={open} setOpen={setOpen} model={model} history={history} />
  if (!layout.railOpen) return null
  return <RailPanel onClose={layout.hideRail}><RailList {...props} fields={fields} parking={parking} open={open} setOpen={setOpen} model={model} history={history} style={IN_PANEL} /></RailPanel>
}

/**
 * The rail's view model, computed once and shared by the list and the keys.
 *
 * It is lifted out of `RailList` on purpose: `listOrder` must walk exactly what
 * is on screen, and the order depends on the window, the tabbed set and the
 * expanded folds — none of which `Lists` alone knows.
 */
function railModel(props: RailProps, parking: ReturnType<typeof createParking>, open: OpenSection, choice: HistoryWindow): RailModel {
  const l = props.lists
  if (!l) throw new Error('railModel without lists')
  const effective = (s: SessionInfo) => parking.effective(s.id, s.sessionStatus ?? 'active')
  // `groupSessions` takes the effective-status map as a per-session function.
  const all = groupSessions(l, (s) => props.unread.isUnread(s), effective)
  // `none` counts the UNFILTERED groups: it means "this account has no
  // sessions", not "this window is empty". Conflated, a 400-session account
  // would be told "No sessions yet" the moment someone chose Today.
  const harness = harnessTabs(l).length
  const none = all.active.length + all.backlog.length + all.done.length + all.canceled.length + harness === 0
  // The window narrows Active-without-a-tab, Done and Canceled; never Backlog,
  // never a session with an open tab, never one waiting for a person.
  const groups = visible(all, choice, props.now, tabbedSessionIds(l))
  const rows = groups.active.length + groups.backlog.length + groups.done.length + groups.canceled.length
  const emptyWindow = choice !== 'all' && !none && rows === 0 && harness === 0
  const shown = { backlog: open === 'backlog', done: open === 'done', canceled: open === 'canceled' }
  const p = parking.problem()
  return { groups, none, emptyWindow, open, shown, problem: p ? problemText(p.error) : null }
}

/** What to say when a row's change did not take. */
function problemText(error: ApiError): string {
  return error.kind === 'refused' ? 'That change was refused.'
    : error.kind === 'unknown' ? 'No answer from Seal; showing what the list says.'
    : 'Seal did not save that change.'
}

const EMPTY_STORE = { get: () => NO_COUNTS, subscribe: () => () => {} }

function RailList({ lists, unread: record, counts: countStore, activeId, starting = false, now, fields: fieldStore, style, harnessIndex, shownAsOf, parking, open, setOpen, model, history }: RailProps & {
  fields: ReturnType<typeof createRowFields>; style?: CSSProperties
  parking: ReturnType<typeof createParking>; open: OpenSection; setOpen: (o: OpenSection) => void; model: RailModel | null
  history: ReturnType<typeof createHistoryWindow>
}) {
  const scroller = useRef<HTMLDivElement>(null)
  // Expanding a fold at the foot of a long list would otherwise expand its rows
  // entirely out of sight and look like nothing happened. The effect moves the
  // open section's heading to the top; it replaces the one the old Archived
  // button carried.
  const openHead = useRef<HTMLButtonElement>(null)
  useEffect(() => {
    if (open && scroller.current && openHead.current) scroller.current.scrollTop = openHead.current.offsetTop - scroller.current.offsetTop
  }, [open])
  useStore(record)
  useStore(parking)
  const counts = useStore(countStore ?? EMPTY_STORE)
  const fields = useStore(fieldStore)
  const choice = useStore(history)
  const effective = (s: SessionInfo) => parking.effective(s.id, s.sessionStatus ?? 'active')
  const look: RowLook = {
    activeId, unread: (s) => record.isUnread(s), counts, fields, now,
    tabOf: (s) => (lists ? sessionTab(lists, s.id) : undefined),
    statusOf: effective, parking,
  }
  if (!lists || !model) return <nav className="rail" aria-label="Sessions" style={style}><NewSessionButton current={starting} /></nav>
  const g = model.groups
  // `none` comes from the model, computed BEFORE the window filter: a rail
  // emptied by the window is not told "No sessions yet" and does not lose the
  // controls that could undo it.
  const none = model.none
  const kindOf = (s: SessionInfo) => sessionKind(lists, s.id)
  const waitingIn = (rows: SessionInfo[]) => rows.filter((s) => sessionKind(lists, s.id) === 'needs-you').length
  const toggle = (which: Exclude<OpenSection, null>) => setOpen(open === which ? null : which)
  // Only the sessions scroll; the wheel over New session or a fold header below them scrolls them too.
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
        <p className="hint" style={{ padding: '12px 8px' }}>No sessions yet. Your sessions appear here, grouped by status.</p>
      ) : (
        <div className="rail-scroll" ref={scroller}>
          <Group label="Active" rows={g.active} kind={kindOf} look={look} />
          <HarnessGroup lists={lists} activeIndex={harnessIndex} look={look} />
          <Fold label="Backlog" rows={g.backlog} open={open === 'backlog'} needsYou={waitingIn(g.backlog)} onToggle={() => toggle('backlog')} kind={kindOf} look={look} headRef={openHead} />
          <Fold label="Done" rows={g.done} open={open === 'done'} needsYou={waitingIn(g.done)} onToggle={() => toggle('done')} kind={kindOf} look={look} headRef={openHead} />
          <Fold label="Canceled" rows={g.canceled} open={open === 'canceled'} needsYou={waitingIn(g.canceled)} onToggle={() => toggle('canceled')} kind={kindOf} look={look} headRef={openHead} />
        </div>
      )}
      <div className="rail-foot">
        {model.problem ? <p className="t-meta rail-problem" role="status">{model.problem}</p> : null}
        {/* Neither control is gated on `none` or on `emptyWindow`: a filter that
            emptied the rail must not also remove the control that could widen
            it again. */}
        {model.emptyWindow ? <p className="t-meta rail-problem" role="status">Nothing in this window. Show all history.</p> : null}
        <HistoryChooser choice={choice} onChange={(w) => history.set(w)} />
        <RowFieldsChooser fields={fields} onChange={(f) => fieldStore.set(f)} />
      </div>
    </nav>
  )
}
