import { useSyncExternalStore } from 'react'

export type Theme = 'light' | 'dark'

const QUERY = '(prefers-color-scheme: dark)'

function subscribe(onChange: () => void): () => void {
  const media = window.matchMedia(QUERY)
  media.addEventListener('change', onChange)
  return () => media.removeEventListener('change', onChange)
}

/** The system's light or dark setting, kept current while the app is open. */
export function useSystemTheme(): Theme {
  return useSyncExternalStore(subscribe, () => (window.matchMedia(QUERY).matches ? 'dark' : 'light'))
}
