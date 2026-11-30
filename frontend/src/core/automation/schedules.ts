import { listSchedules, type Schedule } from '../api/schedules'
import type { Ports } from '../ports'
import { createItemList } from '../settings/list'
import { createSelection } from '../settings/selection'
import { describeSchedule } from './cron'

/**
 * How a schedule stands in the list. Failures in a row are shown even when
 * it is off: Seal switches a schedule off after repeated failures.
 */
export type ScheduleState = { kind: 'failing'; failures: number; enabled: boolean } | { kind: 'on' } | { kind: 'off' }

export function scheduleState(s: Schedule): ScheduleState {
  if (s.failuresInARow > 0) return { kind: 'failing', failures: s.failuresInARow, enabled: s.enabled }
  return s.enabled ? { kind: 'on' } : { kind: 'off' }
}

/** The schedule in plain words when it has a common shape, else as written. */
export const scheduleWords = (s: Pick<Schedule, 'schedule'>): string => describeSchedule(s.schedule) ?? s.schedule

/** The Schedules page: the list and the chosen schedule. Opening it only reads. */
export function createSchedulesPage(ports: Ports) {
  const list = createItemList(() => listSchedules(ports), (s: Schedule) => s.id)
  const selection = createSelection(ports.tabStore, 'schedules')
  return { list, selection }
}

export type SchedulesPage = ReturnType<typeof createSchedulesPage>
