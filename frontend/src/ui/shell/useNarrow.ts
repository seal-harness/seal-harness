import { useSyncExternalStore } from 'react'

// The design's two narrow layouts. 200% zoom on a 1440 px screen leaves 720 px, so it is slim.
const NARROW = '(max-width: 1099.98px)'
const SLIM = '(max-width: 799.98px)'

function useMedia(query: string): boolean {
  return useSyncExternalStore(
    (fn) => {
      const media = window.matchMedia(query)
      media.addEventListener('change', fn)
      return () => media.removeEventListener('change', fn)
    },
    () => window.matchMedia(query).matches,
  )
}

/** Under about 1,100 px: the session list opens from the top bar instead of standing beside the page. */
export function useNarrow(): boolean {
  return useMedia(NARROW)
}

/** Under 800 px: list and editor become two steps and the whole page scrolls. */
export function useSlim(): boolean {
  return useMedia(SLIM)
}
