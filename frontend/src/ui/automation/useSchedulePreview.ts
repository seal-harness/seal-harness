import { useEffect, useState } from 'react'
import { createSchedulePreview, type PreviewState } from '../../core/automation/preview'
import { usePorts, useStore } from '../bind/core'
import { useFeature } from '../bind/live'

/** Seal's answer about this schedule and time zone; null when this server can't preview. */
export function useSchedulePreview(schedule: string, timezone: string): PreviewState | null {
  const ports = usePorts()
  const offered = useFeature('schedule-preview')
  const [preview] = useState(() => createSchedulePreview(ports))
  useEffect(() => { if (offered) preview.ask(schedule, timezone) }, [preview, offered, schedule, timezone])
  useEffect(() => () => preview.stop(), [preview])
  const state = useStore(preview)
  return offered ? state : null
}
