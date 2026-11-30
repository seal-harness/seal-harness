import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import '../styles/fonts.css'
import '../styles/seal.css'
import '../styles/app.css'
import { normaliseAddress, useRoute } from '../ui/shell/router'
import { SessionPage } from '../ui/session/SessionPage'
import { AppShell } from '../ui/shell/AppShell'
import { PortsProvider } from '../ui/bind/core'
import { browserPorts } from '../ui/platform/browserPorts'
import { useSystemTheme } from '../ui/shell/useSystemTheme'

function App() {
  const theme = useSystemTheme()
  const route = useRoute()
  return (
    <AppShell route={route} theme={theme}>
      {route.page === 'session' ? <SessionPage key={route.id} id={route.id} /> : null}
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
