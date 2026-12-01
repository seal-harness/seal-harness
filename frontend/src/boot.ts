import { chooseUi } from './chooseUi'
import { readChoice, THEME_KEY, themeFor } from './core/appearance/theme'

const KEY = 'seal.ui'

function stored(key: string): string | null {
  try { return localStorage.getItem(key) } catch { return null }
}

const { ui, remember } = chooseUi(window.location.search, stored(KEY))
if (remember) {
  try { localStorage.setItem(KEY, remember) } catch { /* the choice just isn't kept */ }
}

// The new app's theme from its first paint, before its code has loaded: the browser draws the empty page dark or light.
if (ui === 'new') {
  const dark = window.matchMedia('(prefers-color-scheme: dark)').matches
  document.documentElement.style.colorScheme = themeFor(readChoice(stored(THEME_KEY)), dark)
}

// Load only the chosen app.
void (ui === 'new' ? import('./app/main') : import('./main'))
