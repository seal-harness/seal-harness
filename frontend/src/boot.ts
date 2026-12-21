import { readChoice, THEME_KEY, themeFor } from './core/appearance/theme'

function stored(key: string): string | null {
  try { return localStorage.getItem(key) } catch { return null }
}

// The app's theme from its first paint, before its code has loaded: the browser draws the empty page dark or light.
const dark = window.matchMedia('(prefers-color-scheme: dark)').matches
document.documentElement.style.colorScheme = themeFor(readChoice(stored(THEME_KEY)), dark)

void import('./app/main')
