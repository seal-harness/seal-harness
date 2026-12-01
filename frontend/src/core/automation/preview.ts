import { previewSchedule } from '../api/schedules'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'

/**
 * Seal's answer about a schedule and time zone being typed:
 * - `none`: nothing to ask about.
 * - `ok`: Seal's next three runs (fewer when it finds no date).
 * - `refused`: Seal can't use it; `code` says which part (`invalid_schedule`, `unknown_time_zone`).
 * - `failed`: Seal didn't answer, so it isn't known.
 */
export type PreviewState =
  | { phase: 'none' }
  | { phase: 'checking' }
  | { phase: 'ok'; nextRuns: string[] }
  | { phase: 'refused'; code: string }
  | { phase: 'failed' }

/** Seal's verdict in words, for the field it is about. */
export const REFUSED = {
  schedule: "Seal can't read this schedule. Check each of its five parts.",
  timezone: "Seal doesn't know this time zone. Pick another one.",
}

/** How long typing must pause before Seal is asked. */
export const PREVIEW_DELAY_MS = 300

/**
 * Asks Seal for a schedule's next runs and its verdict on the time zone.
 * Nothing about either is worked out here. Asks once typing pauses, and an
 * answer to an older question is dropped.
 */
export function createSchedulePreview(ports: Ports): Store<PreviewState> & { ask(schedule: string, timezone: string): void; stop(): void } {
  const store = createStore<PreviewState>({ phase: 'none' })
  let latest = 0
  let cancel = () => {}
  return {
    get: store.get,
    subscribe: store.subscribe,
    ask(schedule, timezone) {
      cancel()
      const mine = ++latest
      if (!schedule.trim()) {
        store.set({ phase: 'none' })
        return
      }
      if (store.get().phase !== 'checking') store.set({ phase: 'checking' })
      cancel = ports.clock.setTimer(PREVIEW_DELAY_MS, () => {
        void previewSchedule(ports, schedule.trim(), timezone).then((r) => {
          if (mine !== latest) return
          if (!r.ok) store.set({ phase: 'failed' })
          else store.set(r.value.valid ? { phase: 'ok', nextRuns: r.value.nextRuns } : { phase: 'refused', code: r.value.code })
        })
      })
    },
    stop() {
      cancel()
      latest++
    },
  }
}
