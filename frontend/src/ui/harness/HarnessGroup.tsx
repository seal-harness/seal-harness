import { useEffect, useRef, useState } from 'react'
import { harnessActivity, harnessTabs, isDead, isRawShell, statusText, stillOpen, tabTitle, type HarnessActivity } from '../../core/harness/tabs'
import { format } from '../../core/routes'
import { rowParts, type RowField } from '../../core/sessions/rowFields'
import { formatAge } from '../../core/time'
import { findSession, type Lists, type OpenTab } from '../../core/wire/session'
import { ChevronDown, ChevronRight, IdleDot, WarnTriangle } from '../kit/icons'
import { navigate } from '../shell/router'
import { TabBadge } from './ChatAddress'

const Dot = () => <svg width="8" height="8" viewBox="0 0 8 8" fill="currentColor" aria-hidden="true"><circle cx="4" cy="4" r="4" /></svg>
const Cross = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}><path d="M4 4 L12 12 M12 4 L4 12" /></svg>
)

/**
 * The status mark of a harness: dead (exited or orphaned) first, then what
 * its session is doing (needs you, working, failed), else running or idle.
 */
export function HarnessMark({ tab, activity = null }: { tab: OpenTab; activity?: HarnessActivity | null }) {
  const text = statusText(tab)
  if (isDead(tab)) return <span className="srow-icon bad" role="img" aria-label={text}><Cross /></span>
  if (activity === 'needs-you') return <span className="srow-icon warn" role="img" aria-label="Needs you"><WarnTriangle /></span>
  if (activity === 'working') return <span className="srow-icon" role="img" aria-label="Working"><span className="spin" style={{ width: 12, height: 12 }} /></span>
  if (activity === 'failed') return <span className="srow-icon bad" role="img" aria-label="Failed"><Cross /></span>
  if (tab.status === 'running') return <span className="srow-icon ok" role="img" aria-label={text}><Dot /></span>
  return <span className="srow-icon faint" role="img" aria-label={text}><IdleDot /></span>
}

/** What the row says under the name: status, then the raw / origin / edited marks. */
export function harnessFacts(tab: OpenTab): string[] {
  return [
    statusText(tab) + (tab.stale ? ' (stale)' : ''),
    isRawShell(tab) ? 'raw' : '',
    tab.origin ?? '',
  ].filter(Boolean)
}

/** How the row's look is chosen: the same details as the session rows, and the time now for the age. */
export type HarnessRowLook = { fields: readonly RowField[]; now: number }

const FACT_TITLES: Record<string, string> = {
  raw: 'A raw shell, not a harness running an agent',
  spawned: 'Seal started this harness',
  adopted: 'This harness ran before Seal took it over',
}

function HarnessRow({ tab, lists, active, look }: { tab: OpenTab; lists: Lists; active: boolean; look: HarnessRowLook }) {
  const title = tabTitle(tab, lists)
  const session = tab.sessionId ? findSession(lists, tab.sessionId) : undefined
  const parts = session ? rowParts(session, look.fields) : []
  return (
    <a
      href={format({ page: 'harness', index: tab.index })}
      className={['srow', active ? 'is-active' : '', isDead(tab) || tab.stale ? 'harness-dim' : ''].filter(Boolean).join(' ')}
      aria-current={active ? 'page' : undefined}
      onClick={(e) => { e.preventDefault(); navigate({ page: 'harness', index: tab.index }) }}
    >
      <HarnessMark tab={tab} activity={harnessActivity(tab, lists)} />
      <span className="grow" style={{ minWidth: 0 }}>
        <span className="srow-title" style={{ display: 'block' }} title={title}>{title}</span>
        <span className="srow-sub" style={{ display: 'block' }}>
          {harnessFacts(tab).map((f, i) => (
            <span key={f}>{i > 0 ? ' · ' : ''}<span title={i === 0 ? `Harness: ${f}` : FACT_TITLES[f]}>{f}</span></span>
          ))}
          {tab.edited && <span className="warn" title="Its window was renamed or moved outside Seal"> · <WarnTriangle /> edited</span>}
          {parts.map((p) => (
            <span key={p.field}> · <span title={p.title}>{p.text}</span></span>
          ))}
        </span>
      </span>
      <span className="srow-end">
        {session && <span className="srow-age">{formatAge(look.now, session.lastActive)}</span>}
        <span className="srow-marks"><TabBadge tab={tab} /></span>
      </span>
    </a>
  )
}

/**
 * The "Harnesses" group of the session list: the open harnesses and raw
 * shells. It can be closed, and opens again when a new harness appears.
 */
export function HarnessGroup({ lists, activeIndex, look }: { lists: Lists; activeIndex?: number; look: HarnessRowLook }) {
  const rows = harnessTabs(lists)
  const [open, setOpen] = useState(true)
  const before = useRef(rows.length)
  useEffect(() => {
    setOpen((o) => stillOpen(o, before.current, rows.length))
    before.current = rows.length
  }, [rows.length])
  if (rows.length === 0) return null
  return (
    <>
      <button
        type="button"
        className="rail-group harness-group"
        aria-expanded={open}
        onClick={() => setOpen((o) => !o)}
      >
        {open ? <ChevronDown /> : <ChevronRight />}
        <span>Harnesses</span><span>{rows.length}</span>
      </button>
      {open && rows.map((t) => <HarnessRow key={`${t.index}:${t.kind}:${t.label ?? ''}`} tab={t} lists={lists} active={t.index === activeIndex} look={look} />)}
    </>
  )
}
