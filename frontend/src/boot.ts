import { chooseUi } from './chooseUi'

const KEY = 'seal.ui'

function stored(): string | null {
  try { return localStorage.getItem(KEY) } catch { return null }
}

const { ui, remember } = chooseUi(window.location.search, stored())
if (remember) {
  try { localStorage.setItem(KEY, remember) } catch { /* the choice just isn't kept */ }
}

// Load only the chosen app.
void (ui === 'new' ? import('./app/main') : import('./main'))
