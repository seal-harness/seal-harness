import { StrictMode, useState } from 'react'
import { createRoot } from 'react-dom/client'
import '../styles/fonts.css'
import '../styles/seal.css'
import '../styles/app.css'
import { getLists } from '../core/api/sessions'
import { createDrafts } from '../core/drafts/drafts'
import { createResource } from '../core/resources/resource'
import { PortsProvider, usePorts, useStore } from '../ui/bind/core'
import { browserPorts } from '../ui/platform/browserPorts'
import { SessionPage } from '../ui/session/SessionPage'
import { AppShell } from '../ui/shell/AppShell'
import { normaliseAddress, useRoute } from '../ui/shell/router'
import { SessionRail } from '../ui/shell/SessionRail'
import { useSystemTheme } from '../ui/shell/useSystemTheme'

function App() {
  const ports = usePorts()
  const theme = useSystemTheme()
  const route = useRoute()
  const [listsResource] = useState(() => createResource(() => getLists(ports)))
  const [drafts] = useState(() => createDrafts(ports.tabStore))
  const lists = useStore(listsResource).data
  const activeId = route.page === 'session' ? route.id : undefined
  return (
    <AppShell route={route} theme={theme}>
      <SessionRail lists={lists} activeId={activeId} now={ports.clock.now()} />
      {route.page === 'session' ? <SessionPage key={route.id} id={route.id} lists={lists} drafts={drafts} /> : null}
    </AppShell>
  )
}

normaliseAddress()

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <PortsProvider ports={browserPorts}>
      <App />
    </PortsProvider>
  </StrictMode>,
)
