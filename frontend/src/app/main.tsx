import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import '../styles/fonts.css'
import '../styles/seal.css'
import '../styles/app.css'
import { useSystemTheme } from '../ui/shell/useSystemTheme'

function App() {
  const theme = useSystemTheme()
  return <div className={`seal-app seal seal-${theme}`} />
}

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <App />
  </StrictMode>,
)
