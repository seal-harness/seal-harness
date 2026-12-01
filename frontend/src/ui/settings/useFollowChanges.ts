import { useEffect } from 'react'
import { followChanges, type ChangedArea } from '../../core/settings/live'
import { useLive } from '../bind/live'

/** Reload the list while the page is open when the gateway says its area changed. */
export function useFollowChanges(area: ChangedArea, list: { refresh(): void }) {
  const live = useLive()
  useEffect(() => followChanges(live, area, list.refresh), [live, area, list])
}
