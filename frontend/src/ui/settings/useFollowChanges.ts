import { useEffect } from 'react'
import { followChanges, type ChangedArea } from '../../core/settings/live'
import { useLive } from '../bind/live'

/** Reload the list while the page is open when the gateway says its area changed. */
export function useFollowChanges(area: ChangedArea, list: { refresh(): void }) {
  const live = useLive()
  useEffect(() => followChanges(live, area, list.refresh), [live, area, list])
}

/**
 * Reload the list when the window gets focus back. For facts that change
 * without the gateway saying so, such as whether Ollama is running.
 */
export function useRefreshOnFocus(list: { refresh(): void }) {
  useEffect(() => {
    const again = () => list.refresh()
    window.addEventListener('focus', again)
    return () => window.removeEventListener('focus', again)
  }, [list])
}
