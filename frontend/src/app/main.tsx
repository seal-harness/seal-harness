import { StrictMode, useEffect, useRef, useState } from 'react'
import { createRoot } from 'react-dom/client'
import '../styles/fonts.css'
import '../styles/seal.css'
import '../styles/app.css'
import { getLists } from '../core/api/sessions'
import { noSessions } from '../core/sessions/list'
import { createGate } from '../core/auth/gate'
import { createDrafts } from '../core/drafts/drafts'
import { createSessionCache } from '../core/sessions/cache'
import { lastSeenFor } from '../core/sessions/lastSeen'
import { createHealthSummary } from '../core/health/summary'
import { createProblemsSummary } from '../core/problems/summary'
import { createLiveLists } from '../core/sessions/liveLists'
import { createUnread } from '../core/sessions/unread'
import { createLiveConnection } from '../core/stream/live'
import { openTranscript } from '../core/transcript/session'
import { AutomationPage } from '../ui/automation/AutomationPage'
import { PortsProvider, usePorts, useStore } from '../ui/bind/core'
import { LiveProvider, useLive } from '../ui/bind/live'
import { browserPorts } from '../ui/platform/browserPorts'
import { browserPasskeys } from '../ui/platform/passkeyDevice'
import { ProblemsProvider, type ProblemsStores } from '../ui/problems/context'
import { HealthPage } from '../ui/problems/HealthPage'
import { ProblemsPage } from '../ui/problems/ProblemsPage'
import { ForkDraftPage } from '../ui/session/ForkDraftPage'
import { NewSessionPage } from '../ui/session/NewSessionPage'
import { SessionPage } from '../ui/session/SessionPage'
import { SettingsPage } from '../ui/settings/SettingsPage'
import { AccessGate } from '../ui/setup/AccessGate'
import { SetupGate } from '../ui/setup/SetupGate'
import { AppShell } from '../ui/shell/AppShell'
import { normaliseAddress, useRoute } from '../ui/shell/router'
import { SessionRail } from '../ui/shell/SessionRail'
import { useSystemTheme } from '../ui/shell/useSystemTheme'

function App() {
  const ports = usePorts()
  const theme = useSystemTheme()
  const route = useRoute()
  const live = useLive()
  const [listsResource] = useState(() => createLiveLists(() => getLists(ports), live))
  useEffect(() => listsResource.follow(), [listsResource])
  const [drafts] = useState(() => createDrafts(ports.tabStore))
  // Sessions opened recently stay in memory, so switching back shows them at once.
  const [transcripts] = useState(() => createSessionCache((id, isOpen) => openTranscript(ports, id, live, isOpen)))
  const [summary] = useState(() => createProblemsSummary(ports, live))
  useEffect(() => summary.follow(), [summary])
  const [health] = useState(() => createHealthSummary(ports, live))
  useEffect(() => health.follow(), [health])
  const [problems] = useState<ProblemsStores>(() => ({ summary, health }))
  const lists = useStore(listsResource).data
  const activeId = route.page === 'session' ? route.id : undefined
  const shown = useRef(activeId)
  shown.current = activeId
  const [unread] = useState(() => createUnread(ports.sharedStore, () => ports.clock.now(), lastSeenFor(ports.sharedStore),
    (id) => id === shown.current && document.visibilityState !== 'hidden'))
  return (
    <ProblemsProvider stores={problems}>
      <AppShell route={route} theme={theme} lists={lists}>
        <SessionRail lists={lists} unread={unread} activeId={activeId} starting={route.page === 'start'} now={ports.clock.now()} />
        {route.page === 'start' ? <NewSessionPage drafts={drafts} first={lists !== undefined && noSessions(lists)} /> : null}
        {route.page === 'session' ? <SessionPage key={route.id} id={route.id} lists={lists} drafts={drafts} transcripts={transcripts} /> : null}
        {route.page === 'fork' ? <ForkDraftPage key={`${route.id}:${route.at}`} id={route.id} at={route.at} lists={lists} drafts={drafts} /> : null}
        {route.page === 'automation' ? <AutomationPage section={route.section} /> : null}
        {route.page === 'automation' ? <AutomationPage section={route.section} runsOf={route.runsOf} /> : null}
        {route.page === 'settings' ? <SettingsPage section={route.section} /> : null}
        {route.page === 'problems' ? (route.section === 'health' ? <HealthPage /> : <ProblemsPage lists={lists} />) : null}
      </AppShell>
    </ProblemsProvider>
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

const gate = createGate(browserPorts, browserPasskeys)

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <PortsProvider ports={browserPorts}>
      <AccessGate gate={gate} support={browserPasskeys.support()}>
        {(access) => <SetupGate isProtected={access.protected}><Live /></SetupGate>}
      </AccessGate>
    </PortsProvider>
  </StrictMode>,
)
