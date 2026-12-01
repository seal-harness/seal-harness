import { useState, useEffect } from 'react'
import type { SessionStatus } from '../types'
import { sessionStatusLabel } from '../types'
import type { StatusSection } from '../types/stream'
import { SessionRow } from './SessionRow'
import type { TabLineField } from '../lib/tabLineConfig'

/** The parking-status accordion at the sidebar bottom: one collapsible header
 *  per non-empty status, only one open at a time, all collapsed initially.
 *
 *  Two structural decisions, both about keeping the sidebar bounded:
 *
 *  * ONE wrapper carries the `maxHeight` and scrolls, rather than each section
 *    being capped individually. Five collapsed headers at
 *    `--bottombar-height` (36px) is already 180px; capping only the OPEN
 *    section would leave the rest as unbounded `shrink-0` chrome that squeezes
 *    the `flex-1` scroll region holding Active Tabs and Recent down to nothing.
 *  * Headers are `position: sticky` inside that wrapper, so a long section can
 *    be scrolled without losing the way back out of it.
 */
export function StatusSections({
  sections,
  statusOf,
  selectedId,
  onSelectSession,
  onSetStatus,
  fields,
}: {
  /** Server-provided groups, already in `SETTABLE_STATUSES` order with empty
   *  groups omitted. */
  sections: StatusSection[]
  /** Resolve a session id to its (possibly optimistically overridden) status. */
  statusOf: (id: string) => SessionStatus | undefined
  selectedId: string | null
  onSelectSession: (id: string) => void
  onSetStatus: (id: string, status: SessionStatus) => void
  fields: TabLineField[]
}) {
  const [openStatus, setOpenStatus] = useState<SessionStatus | null>(null)

  const nonEmpty = sections.filter((s) => s.sessions.length > 0)

  // If the open group disappears (its last session was moved elsewhere), drop
  // the open state rather than rendering an open, empty box.
  useEffect(() => {
    if (openStatus === null) return
    if (!nonEmpty.some((s) => s.status === openStatus)) setOpenStatus(null)
  }, [nonEmpty, openStatus])

  if (nonEmpty.length === 0) return null

  return (
    <div
      data-testid="status-sections"
      className="shrink-0 flex flex-col"
      style={{
        borderTop: '1px solid var(--border)',
        // The shared budget for the whole accordion, not per section.
        maxHeight: '50%',
        overflowY: 'auto',
      }}
    >
      {nonEmpty.map((section) => {
        const expanded = openStatus === section.status
        return (
          <div key={section.status} className="flex flex-col">
            <div
              className="px-3 py-1.5 flex items-center justify-between cursor-pointer shrink-0"
              style={{
                color: 'var(--text-primary)',
                // Keeps the way out of a long section visible while scrolling.
                position: 'sticky',
                top: 0,
                background: 'var(--bg-surface)',
                zIndex: 1,
              }}
              data-testid={`status-header-${section.status}`}
              aria-expanded={expanded}
              onClick={() => setOpenStatus(expanded ? null : section.status)}
            >
              <span
                className="text-xs font-semibold uppercase"
                style={{ letterSpacing: '0.08em' }}
              >
                {sessionStatusLabel[section.status]} ({section.sessions.length})
              </span>
              <span data-testid="collapse-icon" style={{ fontSize: 12 }}>
                {expanded ? '▾' : '▸'}
              </span>
            </div>
            {expanded && (
              <div className="sidebar-scroll">
                {section.sessions.map((s) => (
                  <SessionRow
                    key={s.id}
                    session={s}
                    selected={selectedId === `session:${s.id}`}
                    onSelect={() => onSelectSession(s.id)}
                    status={statusOf(s.id) ?? s.sessionStatus}
                    onSetStatus={(st: SessionStatus) => onSetStatus(s.id, st)}
                    fields={fields}
                  />
                ))}
              </div>
            )}
          </div>
        )
      })}
    </div>
  )
}
