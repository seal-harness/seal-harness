import type { ScheduleRun } from '../api/schedules'
import { failedInARow, runResult, tookText } from './runs'

const run = (patch: Partial<ScheduleRun>): ScheduleRun => ({
  startedAt: '2026-12-01T02:00:00Z', endedAt: '2026-12-01T02:01:48Z', status: 'completed', sessionId: 's1', manual: false, ...patch,
})

it('says how a run ended in a word, and never why a run failed', () => {
  expect(runResult(run({}))).toBe('Finished')
  expect(runResult(run({ status: 'failed' }))).toBe('Failed')
  expect(runResult(run({ status: 'running', endedAt: null }))).toBe('Running')
  expect(runResult(run({ status: 'pending', endedAt: null }))).toBe('Starting')
})

it('says how long a finished run took', () => {
  expect(tookText(run({}))).toBe('1 min 48 s')
  expect(tookText(run({ endedAt: '2026-12-01T02:00:05Z' }))).toBe('5 s')
  expect(tookText(run({ endedAt: '2026-12-01T03:02:03Z' }))).toBe('62 min 03 s')
  expect(tookText(run({ endedAt: null }))).toBeNull()
  expect(tookText(run({ endedAt: 'not a time' }))).toBeNull()
})

it('counts the failures in a row from the newest finished run', () => {
  const failed = run({ status: 'failed' })
  expect(failedInARow([failed, failed, run({}), failed])).toBe(2)
  expect(failedInARow([run({ status: 'running', endedAt: null }), failed, run({})])).toBe(1)
  expect(failedInARow([run({})])).toBe(0)
  expect(failedInARow([])).toBe(0)
})
