import { useState, useMemo } from 'react'
import type { SessionInfo, SessionStatus, TabInfo } from '../types'
import { findSession, tabDisplayLabel, shortenModel, providerFromRuntime } from '../types'
import type { SessionActivityState } from '../types/stream'
import type { StatusSection } from '../types/stream'
import { sortTabsForSidebar, formatAge } from '../lib/tabStatus'
import { type TabLineField, loadTabLineFields, saveTabLineFields } from '../lib/tabLineConfig'
import { ActiveTabs } from './ActiveTabs'
import { RunningHarnesses } from './RunningHarnesses'
import { TabLineConfigBar } from './TabLineConfigBar'
import { SessionRow } from './SessionRow'
import { StatusSections } from './StatusSections'

/** A "Recent Sessions" section header — plain label, no action button.
 *  The "New Tab" button in Active Tabs is the single entry point for
 *  creating new sessions/tabs. */
function RecentSessionsHeader() {
  return (
    <div
      className="px-3 py-1.5 flex items-center"
      style={{ color: 'var(--text-primary)' }}
    >
      <span
        className="text-xs font-semibold uppercase"
        style={{ letterSpacing: '0.08em' }}
      >
        Recent Sessions
      </span>
    </div>
  )
}

export function Sidebar({
  tabs,
  sessions,
  archivedSessions,
  tabSessions = [],
  selectedId,
  sessionActivity,
  onSelectTab,
  onSelectSession,
  onNewTab,
  onSetSessionStatus,
  statusSections,
  statusOverrides,
  statusSessions,
  onCloseTab,
  onDismissTab,
  onAcknowledgeTab,
  onReleaseTab,
}: {
  tabs: TabInfo[]
  sessions: SessionInfo[]
  archivedSessions: SessionInfo[]
  /** SessionInfo for sessions backing an OPEN tab (deduped out of `sessions`).
   *  Optional/defaulted so presentational tests can omit it; the live App
   *  always supplies it so active-tab labels resolve. */
  tabSessions?: SessionInfo[]
  selectedId: string | null
  sessionActivity?: Record<string, SessionActivityState>
  onSelectTab: (index: number) => void
  onSelectSession: (id: string) => void
  onNewTab: () => void
  onSetSessionStatus: (id: string, status: SessionStatus) => void
  statusSections?: StatusSection[]
  /** Optimistic status overrides, consulted before the server value. */
  statusOverrides?: Map<string, SessionStatus>
  statusSessions?: SessionInfo[]
  onCloseTab: (index: number) => void
  onDismissTab: (index: number) => void
  onAcknowledgeTab: (index: number) => void
  onReleaseTab: (index: number) => void
}) {
  // Harnesses (the harness-registry rows, kind "harness") get their own
  // "Running Harnesses" section; everything else stays under "Active Tabs".

  // Configurable tab second-line fields — loaded once from localStorage on
  // mount, updated via the TabLineConfigBar at the sidebar bottom, and
  // persisted on every change so the selection survives reloads.
  const [tabLineFields, setTabLineFields] = useState<TabLineField[]>(() => loadTabLineFields())
  const handleTabLineFieldsChange = (fields: TabLineField[]) => {
    setTabLineFields(fields)
    saveTabLineFields(fields)
  }

  const harnessTabs = tabs.filter((t) => t.kind === 'harness')
  const otherTabs = tabs.filter((t) => t.kind !== 'harness')
  // A tab's display label = its backing session's title (so it reads
  // identically to its Recent Sessions row), falling back to the harness
  // `label` then an ellipsis — never blank. Computed once here so both
  // ActiveTabs and RunningHarnesses share the SAME join.
  const tabLabel = (tab: TabInfo): string =>
    tabDisplayLabel(tab, findSession(tab.session_id, sessions, archivedSessions, tabSessions))

  // The shortened model id this tab's session was started with, or empty
  // string when no model is known (no backing session, or session with
  // no model). Centralized here so both ActiveTabs and RunningHarnesses
  // share the same session-join — mirrors the tabLabel pattern.
  const tabModel = (tab: TabInfo): string => {
    const session = findSession(tab.session_id, sessions, archivedSessions, tabSessions)
    if (!session || !session.model) return ''
    return shortenModel(session.model)
  }

  // The repo URL cloned into the tab's session's workdir, or null when no
  // repo is associated. Centralized here so both ActiveTabs and
  // RunningHarnesses share the same session-join.
  const tabRepoUrl = (tab: TabInfo): string | null => {
    const session = findSession(tab.session_id, sessions, archivedSessions, tabSessions)
    return session?.repoUrl ?? null
  }

  // The display name of the agent bound to the tab's session, or null when
  // no agent is active. Centralized here so both ActiveTabs and
  // RunningHarnesses share the same session-join.
  const tabAgent = (tab: TabInfo): string | null => {
    const session = findSession(tab.session_id, sessions, archivedSessions, tabSessions)
    return session?.agent ?? null
  }

  // The provider label extracted from the session's runtime field.
  const tabProvider = (tab: TabInfo): string => {
    const session = findSession(tab.session_id, sessions, archivedSessions, tabSessions)
    return session ? providerFromRuntime(session.runtime) : ''
  }

  // The starting channel of the tab's session (e.g. "web", "signal", "cli"),
  // or null when no channel was recorded. Centralized here so both
  // ActiveTabs and RunningHarnesses share the same session-join.
  const tabChannel = (tab: TabInfo): string | null => {
    const session = findSession(tab.session_id, sessions, archivedSessions, tabSessions)
    return session?.channel ?? null
  }

  // The execution machine of the tab's session. `SessionInfo.machine` is
  // non-null from the server, but a tab may have no backing session (a raw
  // harness tab), so this stays nullable and the renderer omits the column.
  const tabMachine = (tab: TabInfo): string | null => {
    const session = findSession(tab.session_id, sessions, archivedSessions, tabSessions)
    return session?.machine ?? null
  }

  // Coarse age pill for a tab — mirrors the Recent Sessions age pill, which
  // uses activity.lastEntryAt ?? session.lastActive. Tabs without a backing
  // session (e.g. raw shell tabs) or any activity frame render no pill.
  const tabAgeText = (tab: TabInfo): string => {
    if (!tab.session_id) return ''
    const session = findSession(tab.session_id, sessions, archivedSessions, tabSessions)
    if (!session) return ''
    const activity = sessionActivity?.[tab.session_id]
    return formatAge(activity?.lastEntryAt ?? session.lastActive) || 'now'
  }

  // Active Tabs sort: Idle Unread → Idle Read → Thinking, newest
  // last-user-message first within each bucket. The activity state comes
  // from the per-session stream; the sort key is the backing session's
  // lastUserMessageAt (falls back to lastActive/createdAt).
  const sortedOtherTabs = useMemo(
    () => sortTabsForSidebar(
      otherTabs.map((tab) => ({
        tab,
        session: findSession(tab.session_id, sessions, archivedSessions, tabSessions),
        activity: tab.session_id ? sessionActivity?.[tab.session_id] : undefined,
      })),
    ),
    [otherTabs, sessions, archivedSessions, tabSessions, sessionActivity],
  )

  // Defense-in-depth: the backend guarantees (via partitionSessions) no
  // tab-backed session is in `sessions`, but a buggy WS frame could violate
  // that — this filter drops any session that's also in `tabs[].session_id`
  // so the sidebar never shows a duplicate. The backend is the source of
  // truth; this is the safety net.
  // A row's effective status: the optimistic override wins over the server
  // value. `recent` is the Recent list's own default, so an unknown status on
  // a Recent row reads as `recent`; elsewhere `undefined` stays undefined so a
  // row does not claim a fact the server never stated.
  const statusOf = (id: string): SessionStatus | undefined =>
    statusOverrides?.get(id)
      ?? statusSessions?.find((s) => s.id === id)?.sessionStatus
      ?? archivedSessions.find((s) => s.id === id)?.sessionStatus
      ?? (sessions.some((s) => s.id === id) ? 'recent' : undefined)

  const recentSessions = sessions.filter(
    (s) => !tabs.some((t) => t.session_id === s.id)
  )

  return (
    <div
      className="shrink-0 flex flex-col"
      style={{ width: 'var(--sidebar-width)', background: 'var(--bg-surface)', borderRight: '1px solid var(--border)' }}
    >
      <div className="flex-1 overflow-y-auto sidebar-scroll py-1 min-h-0">
        <ActiveTabs
          tabs={sortedOtherTabs}
          selectedId={selectedId}
          sessionActivity={sessionActivity}
          tabLabel={tabLabel}
          tabModel={tabModel}
          tabAgeText={tabAgeText}
          tabRepoUrl={tabRepoUrl}
          tabAgent={tabAgent}
          tabProvider={tabProvider}
          tabChannel={tabChannel}
          tabMachine={tabMachine}
          fields={tabLineFields}
          onSelectTab={onSelectTab}
          onNewTab={onNewTab}
          onCloseTab={onCloseTab}
          onDismiss={onDismissTab}
          onAcknowledge={onAcknowledgeTab}
          onRelease={onReleaseTab}
          onSetStatus={onSetSessionStatus}
          statusOf={(t) => (t.session_id ? statusOf(t.session_id) : undefined)}
        />

        <RunningHarnesses
          tabs={harnessTabs}
          selectedId={selectedId}
          sessionActivity={sessionActivity}
          tabLabel={tabLabel}
          tabModel={tabModel}
          tabAgeText={tabAgeText}
          tabRepoUrl={tabRepoUrl}
          tabAgent={tabAgent}
          tabProvider={tabProvider}
          tabChannel={tabChannel}
          tabMachine={tabMachine}
          fields={tabLineFields}
          onSelectTab={onSelectTab}
          onCloseTab={onCloseTab}
          onDismiss={onDismissTab}
          onAcknowledge={onAcknowledgeTab}
          onRelease={onReleaseTab}
          onSetStatus={onSetSessionStatus}
          statusOf={(t) => (t.session_id ? statusOf(t.session_id) : undefined)}
        />
        <RecentSessionsHeader/>
        {recentSessions.map((s) => (
          <SessionRow
            key={s.id}
            session={s}
            selected={selectedId === `session:${s.id}`}
            onSelect={() => onSelectSession(s.id)}
            status={statusOf(s.id)}
            onSetStatus={(st) => onSetSessionStatus(s.id, st)}
            activity={sessionActivity?.[s.id]}
            fields={tabLineFields}
          />
        ))}
      </div>
      <StatusSections
        sections={statusSections ?? []}
        statusOf={statusOf}
        selectedId={selectedId}
        onSelectSession={onSelectSession}
        onSetStatus={onSetSessionStatus}
        fields={tabLineFields}
      />
      <TabLineConfigBar
        fields={tabLineFields}
        onFieldsChange={handleTabLineFieldsChange}
      />
    </div>
  )
}
