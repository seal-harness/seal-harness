import type { ScheduleRun } from '../api/schedules'

/** How a run ended, in a word. A failed run says only that: Seal sends no reason. */
export function runResult(r: ScheduleRun): string {
  switch (r.status) {
    case 'completed': return 'Finished'
    case 'failed': return 'Failed'
    case 'running': return 'Running'
    case 'pending': return 'Starting'
  }
}

/** How long a run took, such as "1 min 48 s"; null until it ended. */
export function tookText(r: ScheduleRun): string | null {
  const ms = r.endedAt === null ? NaN : Date.parse(r.endedAt) - Date.parse(r.startedAt)
  if (Number.isNaN(ms) || ms < 0) return null
  const s = Math.round(ms / 1000)
  if (s < 60) return `${s} s`
  return `${Math.floor(s / 60)} min ${String(s % 60).padStart(2, '0')} s`
}

/** How many of the newest ended runs failed in a row. Runs still open are skipped. */
export function failedInARow(runs: readonly ScheduleRun[]): number {
  let n = 0
  for (const r of runs) {
    if (r.status === 'pending' || r.status === 'running') continue
    if (r.status !== 'failed') break
    n++
  }
  return n
}
