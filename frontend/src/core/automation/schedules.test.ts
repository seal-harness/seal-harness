import type { Schedule } from '../api/schedules'
import { createFakePorts } from '../connection/fakePorts'
import { createSchedulesPage, scheduleState, scheduleWords } from './schedules'

const tick = () => new Promise((done) => setTimeout(done))

const wire = (id: string, extra: Record<string, unknown> = {}) => ({
  id, name: id, schedule: '0 3 * * *', timezone: null, prompt: 'Check things', agent_def_id: null, provider: null, model: null,
  enabled: true, one_shot: false, created_at: 't', updated_at: 't', last_fire: null, run_count: 0, consecutive_failures: 0, ...extra,
})

const sched = (over: Partial<Schedule>): Schedule => ({
  id: 'a', name: 'a', schedule: '0 3 * * *', timezone: null, message: 'm', agentId: null, enabled: true, lastRun: null, runs: 0, failuresInARow: 0, ...over,
})

it('opening the page reads the list once and writes nothing', async () => {
  const fake = createFakePorts()
  const writes: string[] = []
  fake.ports.tabStore.set = (k) => { writes.push(k) }
  fake.ports.http = (req) => { fake.requests.push(req); return Promise.resolve({ status: 200, body: [wire('nightly', { timezone: 'Europe/Berlin', consecutive_failures: 2 })] }) }
  const page = createSchedulesPage(fake.ports)
  await tick()
  expect(fake.requests.map((r) => `${r.method} ${r.path}`)).toEqual(['GET /api/cron'])
  expect(page.list.get().data).toEqual([sched({ id: 'nightly', name: 'nightly', timezone: 'Europe/Berlin', message: 'Check things', failuresInARow: 2 })])
  expect(writes).toEqual([])
})

it('failures in a row show whether the schedule is on or off', () => {
  expect(scheduleState(sched({ failuresInARow: 2 }))).toEqual({ kind: 'failing', failures: 2, enabled: true })
  expect(scheduleState(sched({ enabled: false, failuresInARow: 5 }))).toEqual({ kind: 'failing', failures: 5, enabled: false })
  expect(scheduleState(sched({ enabled: false }))).toEqual({ kind: 'off' })
  expect(scheduleState(sched({}))).toEqual({ kind: 'on' })
})

it('shows uncommon schedule text as written', () => {
  expect(scheduleWords({ schedule: '0 3 * * *' })).toBe('Every day at 03:00')
  expect(scheduleWords({ schedule: '0 3 1-7 * 1' })).toBe('0 3 1-7 * 1')
})
