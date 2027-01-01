import { StrictMode, useEffect, useRef, useState } from 'react'
import { createRoot } from 'react-dom/client'
import '../styles/fonts.css'
import '../styles/seal.css'
import '../styles/app.css'
import { getLists } from '../core/api/sessions'
import { noSessions } from '../core/sessions/list'
import { showsSessions } from '../core/routes'
import { createGate } from '../core/auth/gate'
import { createDrafts } from '../core/drafts/drafts'
import { createSessionCache } from '../core/sessions/cache'
import { lastSeenFor } from '../core/sessions/lastSeen'
import { createHealthSummary } from '../core/health/summary'
import { createLiveLists } from '../core/sessions/liveLists'
import { createUnread } from '../core/sessions/unread'
import { createUnreadCounts } from '../core/sessions/unreadCount'
import { createLiveConnection } from '../core/stream/live'
import { openTranscript } from '../core/transcript/session'
import { perf, restorePerf } from '../core/perf/perf'
import { AutomationPage } from '../ui/automation/AutomationPage'
import { PortsProvider, usePorts, useStore } from '../ui/bind/core'
import { LiveProvider, useLive } from '../ui/bind/live'
import { FilesPage } from '../ui/files/FilesPage'
import { useOfflineSince } from '../ui/session/OfflineNotice'
import { browserPorts } from '../ui/platform/browserPorts'
import { browserPasskeys } from '../ui/platform/passkeyDevice'
import { HarnessPage } from '../ui/harness/HarnessPage'
import { TabAddress } from '../ui/harness/TabAddress'
import { HealthProvider } from '../ui/health/context'
import { HealthPage } from '../ui/health/HealthPage'
import { MachinesPage } from '../ui/machines/MachinesPage'
import { PerfPanel } from '../ui/perf/PerfPanel'
import { ForkDraftPage } from '../ui/session/ForkDraftPage'
import { NewSessionPage } from '../ui/session/NewSessionPage'
import { SessionPage } from '../ui/session/SessionPage'
import { SubagentPage } from '../ui/session/SubagentPage'
import { SettingsPage } from '../ui/settings/SettingsPage'
import { RecorderProvider } from '../ui/recording/context'
import { AccessGate } from '../ui/setup/AccessGate'
import { SetupGate } from '../ui/setup/SetupGate'
import { AppShell } from '../ui/shell/AppShell'
import { normaliseAddress, useRoute } from '../ui/shell/router'
import { SessionRail } from '../ui/shell/SessionRail'
import { useTheme } from '../ui/shell/useTheme'

function App() {
  const ports = usePorts()
  const theme = useTheme()
  const route = useRoute()
  const live = useLive()
  const [listsResource] = useState(() => createLiveLists(() => getLists(ports), live))
  useEffect(() => listsResource.follow(), [listsResource])
  const [drafts] = useState(() => createDrafts(ports.tabStore))
  // Sessions opened recently stay in memory, so switching back shows them at once.
    const [transcripts] = useState(() => createSessionCache((id, isOpen) => openTranscript(ports, id, live, isOpen)))
  const [health] = useState(() => createHealthSummary(ports, live))
  useEffect(() => health.follow(), [health])
  const lists = useStore(listsResource).data
  const offlineSince = useOfflineSince()
  const activeId = route.page === 'session' ? route.id : undefined
  const shown = useRef(activeId)
  shown.current = activeId
  const [unread] = useState(() => createUnread(ports.sharedStore, () => ports.clock.now(), lastSeenFor(ports.sharedStore),
    (id) => id === shown.current && document.visibilityState !== 'hidden'))
  const [counts] = useState(() => createUnreadCounts(live, lastSeenFor(ports.sharedStore), (id) => id === shown.current && document.visibilityState !== 'hidden'))
  useEffect(() => counts.follow(), [counts])
  return (
    <HealthProvider store={health}>
      <AppShell route={route} theme={theme}>
        {showsSessions(route) ? <SessionRail lists={lists} unread={unread} counts={counts} activeId={activeId} harnessIndex={route.page === 'harness' ? route.index : undefined} starting={route.page === 'start'} now={ports.clock.now()} shownAsOf={offlineSince} /> : null}
        {route.page === 'start' ? <NewSessionPage drafts={drafts} first={lists !== undefined && noSessions(lists)} /> : null}
        {route.page === 'session' ? <SessionPage key={route.id} id={route.id} lists={lists} drafts={drafts} transcripts={transcripts} /> : null}
        {route.page === 'child' ? <SubagentPage key={`${route.id}:${route.child}`} parentId={route.id} childId={route.child} /> : null}
        {route.page === 'fork' ? <ForkDraftPage key={`${route.id}:${route.at}`} id={route.id} at={route.at} lists={lists} drafts={drafts} /> : null}
        {route.page === 'automation' ? <AutomationPage section={route.section} /> : null}
        {route.page === 'settings' ? <SettingsPage section={route.section} /> : null}
        {route.page === 'health' ? <HealthPage /> : null}
        {route.page === 'files' ? <FilesPage path={route.path} /> : null}
        {route.page === 'machines' ? <MachinesPage /> : null}
        {route.page === 'harness' ? <HarnessPage key={route.index} index={route.index} lists={lists} /> : null}
        {route.page === 'tab' ? <TabAddress index={route.index} /> : null}
        <PerfPanel />
      </AppShell>
    </HealthProvider>
  )
}

/** The gateway's live stream: this page's own origin; the dev server forwards it under /api. */
function streamUrl(): string {
  const proto = window.location.protocol === 'https:' ? 'wss:' : 'ws:'
  return `${proto}//${window.location.host}${import.meta.env.DEV ? '/api/stream' : '/'}`
}

/** The live stream opens only once this browser may use the app. */
let live: ReturnType<typeof createLiveConnection> | null = null
function Live() {
  live ??= createLiveConnection(browserPorts, streamUrl())
  return <LiveProvider live={live}><App /></LiveProvider>
}

normaliseAddress()
// The performance panel's setting, before anything is loaded, so the first loads are timed.
restorePerf(perf, browserPorts)

const gate = createGate(browserPorts, browserPasskeys)

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <PortsProvider ports={browserPorts}>
      {/* Above the shell, so a resize that swaps the top bar's two markups cannot
          remake the recorder and lose a recording in progress. */}
      <RecorderProvider>
      <AccessGate gate={gate} support={browserPasskeys.support()}>
        {(access) => <SetupGate isProtected={access.protected}><Live /></SetupGate>}
      </AccessGate>
      </RecorderProvider>
    </PortsProvider>
  </StrictMode>,
)
