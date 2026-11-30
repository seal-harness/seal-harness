import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'

function App() {
  return <div className="seal-app" />
}

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <App />
  </StrictMode>,
)
