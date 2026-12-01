import { useEffect, useRef, useState } from 'react'
import { harnessTabs, isDead, isRawShell, statusText, stillOpen, tabTitle } from '../../core/harness/tabs'
import { format } from '../../core/routes'
import type { Lists, OpenTab } from '../../core/wire/session'
import { ChevronDown, ChevronRight, IdleDot, WarnTriangle } from '../kit/icons'
import { navigate } from '../shell/router'

const Dot = () => <svg width="8" height="8" viewBox="0 0 8 8" fill="currentColor" aria-hidden="true"><circle cx="4" cy="4" r="4" /></svg>
const Cross = () => (
  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" style={{ flexShrink: 0 }}><path d="M4 4 L12 12 M12 4 L4 12" /></svg>
)

/** The status mark of a harness: running, idle, or dead (exited or orphaned). */
export function HarnessMark({ tab, working }: { tab: OpenTab; working: boolean }) {
  const text = statusText(tab)
  if (working && !isDead(tab)) return <span className="srow-icon" role="img" aria-label="Working"><span className="spin" style={{ width: 12, height: 12 }} /></span>
  if (isDead(tab)) return <span className="srow-icon bad" role="img" aria-label={text}><Cross /></span>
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

function HarnessRow({ tab, lists, active }: { tab: OpenTab; lists: Lists; active: boolean }) {
  const title = tabTitle(tab, lists)
  const working = tab.sessionId !== null && lists.thinkingSessionIds.includes(tab.sessionId)
  return (
    <a
      href={format({ page: 'harness', index: tab.index })}
      className={['srow', active ? 'is-active' : '', isDead(tab) || tab.stale ? 'harness-dim' : ''].filter(Boolean).join(' ')}
      aria-current={active ? 'page' : undefined}
      title={title}
      onClick={(e) => { e.preventDefault(); navigate({ page: 'harness', index: tab.index }) }}
    >
      <HarnessMark tab={tab} working={working} />
      <span className="grow" style={{ minWidth: 0 }}>
        <span className="srow-title" style={{ display: 'block' }}>{title}</span>
        <span className="srow-sub" style={{ display: 'block' }}>
          {harnessFacts(tab).join(' · ')}
          {tab.edited && <span className="warn"> · <WarnTriangle /> edited</span>}
        </span>
      </span>
    </a>
  )
}

/**
 * The "Harnesses" group of the session list: the open harnesses and raw
 * shells. It can be closed, and opens again when a new harness appears.
 */
export function HarnessGroup({ lists, activeIndex }: { lists: Lists; activeIndex?: number }) {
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
      {open && rows.map((t) => <HarnessRow key={`${t.index}:${t.kind}:${t.label ?? ''}`} tab={t} lists={lists} active={t.index === activeIndex} />)}
    </>
  )
}
