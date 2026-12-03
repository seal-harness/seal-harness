import { useEffect } from 'react'
import { followChanges, type ChangedArea } from '../../core/settings/live'
import { useLive } from '../bind/live'

/**
 * Reload the list while the page is open when the gateway says its area
 * changed. Facts outside Seal, such as whether Ollama is running, come the
 * same way: the gateway says when what it sees has changed.
 */
export function useFollowChanges(area: ChangedArea, list: { refresh(): void }) {
  const live = useLive()
  useEffect(() => followChanges(live, area, list.refresh), [live, area, list])
}
