import { createFakePorts } from '../connection/fakePorts'
import { createSchedulePreview, PREVIEW_DELAY_MS } from './preview'

function setup() {
  const fake = createFakePorts()
  const preview = createSchedulePreview(fake.ports)
  const settle = async () => { fake.advance(PREVIEW_DELAY_MS); await new Promise((r) => setTimeout(r, 0)) }
  return { ...fake, preview, settle }
}

it("shows Seal's own next runs and works out none itself", async () => {
  const t = setup()
  // Times no browser rule would give for this schedule: only Seal's answer is shown.
  const seal = ['2030-01-01T00:07:00Z', '2031-02-02T00:07:00Z', '2032-03-03T00:07:00Z']
  t.answerHttp(() => ({ status: 200, body: { valid: true, nextRuns: seal } }))
  t.preview.ask('0 3 * * *', 'Europe/Berlin')
  expect(t.preview.get()).toEqual({ phase: 'checking' })
  await t.settle()
  expect(t.preview.get()).toEqual({ phase: 'ok', nextRuns: seal })
  expect(t.requests.map((r) => [r.method, r.path, r.body])).toEqual([['POST', '/api/cron/preview', { schedule: '0 3 * * *', timezone: 'Europe/Berlin' }]])
})

it('takes a time zone Seal refuses as refused, even one this browser knows', async () => {
  const t = setup()
  t.answerHttp(() => ({ status: 200, body: { valid: false, code: 'unknown_time_zone', field: 'timezone', error: 'x' } }))
  t.preview.ask('0 3 * * *', 'America/Ciudad_Juarez')
  await t.settle()
  expect(t.preview.get()).toEqual({ phase: 'refused', code: 'unknown_time_zone' })
})

it('asks once typing stops, and an older answer never replaces a newer one', async () => {
  const t = setup()
  const answers: ((v: { status: number; body: unknown }) => void)[] = []
  t.answerHttp(() => new Promise((resolve) => answers.push(resolve)))
  t.preview.ask('0', '')
  t.preview.ask('0 3', '')
  t.preview.ask('0 3 * * *', '')
  await t.settle()
  expect(t.requests).toHaveLength(1)
  t.preview.ask('0 4 * * *', '')
  await t.settle()
  answers[1]!({ status: 200, body: { valid: true, nextRuns: ['new'] } })
  await new Promise((r) => setTimeout(r, 0))
  answers[0]!({ status: 200, body: { valid: true, nextRuns: ['old'] } })
  await new Promise((r) => setTimeout(r, 0))
  expect(t.preview.get()).toEqual({ phase: 'ok', nextRuns: ['new'] })
})

it('asks nothing for an empty schedule, and says when Seal could not be asked', async () => {
  const t = setup()
  t.preview.ask('  ', 'Europe/Berlin')
  await t.settle()
  expect(t.preview.get()).toEqual({ phase: 'none' })
  expect(t.requests).toHaveLength(0)
  t.answerHttp(() => ({ status: 500, body: {} }))
  t.preview.ask('0 3 * * *', '')
  await t.settle()
  expect(t.preview.get()).toEqual({ phase: 'failed' })
})
