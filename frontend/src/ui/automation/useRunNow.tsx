import { useState } from 'react'
import type { ActionState } from '../../core/actions/runner'
import { createRunNow } from '../../core/automation/runNow'
import { usePorts, useStore } from '../bind/core'
import { useFeature } from '../bind/live'

/** Run now for one schedule; `offered` is false when this server can't run a schedule on demand. */
export function useRunNow(scheduleId: string): { offered: boolean; state: ActionState; start(): void } {
  const ports = usePorts()
  const offered = useFeature('schedule-run')
  const [run] = useState(() => createRunNow(ports, scheduleId))
  const state = useStore(run)
  return { offered, state, start: () => void run.start() }
}

/** What the last Run now did, in words; null before the first click. */
export function runNowText(s: ActionState): string | null {
  switch (s.phase) {
    case 'idle': return null
    case 'pending': return 'Starting a run…'
    case 'done': return 'Run started. It opens its own session.'
    case 'refused': return s.error.message
    case 'failed': return `The run was not started. ${s.error.message}`
    case 'unknown': return 'No answer from Seal, so it is not known whether the run started. Run now again won\'t start a second one.'
  }
}

/** The Run now button and what its last click did. Nothing when the server can't run a schedule on demand. */
export function RunNowButton({ scheduleId, className = 'btn' }: { scheduleId: string; className?: string }) {
  const r = useRunNow(scheduleId)
  if (!r.offered) return null
  const text = runNowText(r.state)
  const bad = r.state.phase === 'refused' || r.state.phase === 'failed' || r.state.phase === 'unknown'
  return (
    <>
      {text ? <span className={bad ? 'warn t-meta' : 't-meta'} role="status">{text}</span> : null}
      <button type="button" className={className} disabled={r.state.phase === 'pending'} onClick={r.start}>Run now</button>
    </>
  )
}
