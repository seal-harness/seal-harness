import { useEffect, useRef, useState } from 'react'
import type { SessionStatus, TabInfo } from '../types'
import type { TabLineField } from '../lib/tabLineConfig'
import type { SessionActivityState } from '../types/stream'
import { TabRow } from './ActiveTabs'

/** Collapsible "Running Harnesses" section. Renders the harness-kind tabs
 *  (the harness registry rows) as their own list, separate from "Active Tabs".
 *
 *  Accordion behaviour: starts expanded, can be collapsed by clicking the
 *  header, and AUTO-EXPANDS whenever a new harness appears (the count grows) so
 *  a freshly-spawned harness is never hidden behind a collapsed section. */
export function RunningHarnesses({
  tabs,
  selectedId,
  sessionActivity,
  tabModel,
  tabLabel,
  tabAgeText,
  tabRepoUrl,
  tabAgent,
  tabProvider,
  tabChannel,
  tabMachine,
  fields,
  onSelectTab,
  onCloseTab,
  onSetStatus,
  statusOf,
  onDismiss,
  onAcknowledge,
  onRelease,
}: {
  tabs: TabInfo[]
  selectedId: string | null
  sessionActivity?: Record<string, SessionActivityState>
  /** Resolve a tab to the shortened model id its session was started with,
   *  or empty string when no model is known. See ActiveTabs.tabModel. */
  tabModel: (tab: TabInfo) => string
  /** Resolve a tab to its display label — see ActiveTabs.tabLabel. */
  tabLabel: (tab: TabInfo) => string
  /** Resolve a tab to its coarse age pill text — see ActiveTabs.tabAgeText. */
  tabAgeText: (tab: TabInfo) => string
  /** Resolve a tab to the repo URL — see ActiveTabs.tabRepoUrl. */
  tabRepoUrl: (tab: TabInfo) => string | null
  /** Resolve a tab to the agent display name — see ActiveTabs.tabAgent. */
  tabAgent: (tab: TabInfo) => string | null
  /** Resolve a tab to the provider label — see ActiveTabs.tabProvider. */
  tabProvider: (tab: TabInfo) => string
  /** Resolve a tab to the starting channel — see ActiveTabs.tabChannel. */
  tabChannel: (tab: TabInfo) => string | null
  /** Resolve a tab to its session's execution machine — see ActiveTabs. */
  tabMachine: (tab: TabInfo) => string | null
  /** Ordered list of fields to render on each tab's second line. */
  fields: TabLineField[]
  onSelectTab: (index: number) => void
  onCloseTab: (index: number) => void
  onSetStatus?: (id: string, status: SessionStatus) => void
  statusOf?: (tab: TabInfo) => SessionStatus | undefined
  onDismiss: (index: number) => void
  onAcknowledge: (index: number) => void
  onRelease: (index: number) => void
}) {
  const [expanded, setExpanded] = useState(true)
  const prevCount = useRef(tabs.length)

  // Auto-expand when a new harness is added (count increases). We compare
  // against the previous render's count so a user-initiated collapse sticks
  // until the next harness actually appears.
  useEffect(() => {
    if (tabs.length > prevCount.current) setExpanded(true)
    prevCount.current = tabs.length
  }, [tabs.length])

  if (tabs.length === 0) return null

  return (
    <div data-testid="running-harnesses-section">
      <div
        className="px-3 py-1.5 flex items-center justify-between cursor-pointer"
        style={{ color: 'var(--text-primary)' }}
        onClick={() => setExpanded((e) => !e)}
      >
        <span className="text-xs font-semibold uppercase" style={{ letterSpacing: '0.08em' }}>
          Running Harnesses
        </span>
        <span data-testid="running-harnesses-collapse-icon" style={{ fontSize: 12 }}>
          {expanded ? '▾' : '▸'}
        </span>
      </div>
      {expanded &&
        tabs.map((tab) => (
          <TabRow
            key={tab.index}
            tab={tab}
            label={tabLabel(tab)}
            selected={selectedId === `tab:${tab.index}`}
            onSelect={() => onSelectTab(tab.index)}
            onClose={() => onCloseTab(tab.index)}
            onSetStatus={tab.session_id && onSetStatus ? (st) => onSetStatus(tab.session_id!, st) : undefined}
            sessionStatus={statusOf?.(tab)}
            onDismiss={() => onDismiss(tab.index)}
            onAcknowledge={() => onAcknowledge(tab.index)}
            onRelease={() => onRelease(tab.index)}
            activity={tab.session_id ? sessionActivity?.[tab.session_id] : undefined}
            model={tabModel(tab)}
            ageText={tabAgeText(tab)}
            repoUrl={tabRepoUrl(tab)}
            agent={tabAgent(tab)}
            provider={tabProvider(tab)}
            channel={tabChannel(tab)}
            machine={tabMachine(tab)}
            fields={fields}
          />
        ))}
    </div>
  )
}
