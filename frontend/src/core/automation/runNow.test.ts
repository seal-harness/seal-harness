import { createFakePorts } from '../connection/fakePorts'
import { createRunNow } from './runNow'

const started = { ok: true, duplicate: false, changeId: 'x', run: { startedAt: '2026-12-01T10:00:00Z', endedAt: null, status: 'running', sessionId: 's1', manual: true } }
const ids = (t: ReturnType<typeof createFakePorts>) => t.requests.map((r) => (r.body as { changeId: string }).changeId)

it('sends one request per click; clicks while it is under way start nothing', async () => {
  const t = createFakePorts()
  let answer: (v: { status: number; body: unknown }) => void = () => {}
  t.answerHttp(() => new Promise((resolve) => { answer = resolve }))
  const run = createRunNow(t.ports, 'n1')
  const first = run.start()
  void run.start()
  void run.start()
  answer({ status: 200, body: started })
  expect((await first).phase).toBe('done')
  expect(t.requests.map((r) => [r.method, r.path])).toEqual([['POST', '/api/cron/n1/run']])
})

it('a retry after no answer sends the same change id, so Seal starts the run once', async () => {
  const t = createFakePorts()
  t.answerHttp(() => Promise.reject(new Error('network')))
  const run = createRunNow(t.ports, 'n1')
  expect((await run.start()).phase).toBe('unknown')
  t.answerHttp(() => ({ status: 200, body: { ...started, duplicate: true } }))
  expect((await run.start()).phase).toBe('done')
  expect(ids(t)).toEqual(['id-1', 'id-1'])
  await run.start()
  expect(ids(t)).toEqual(['id-1', 'id-1', 'id-2'])
})

it("says a run is already in progress when Seal refuses for that, and shows a person-only refusal as refused, not done", async () => {
  const t = createFakePorts()
  t.answerHttp(() => ({ status: 409, body: { error: 'x', code: 'run_in_progress' } }))
  const run = createRunNow(t.ports, 'n1')
  expect(await run.start()).toEqual({ phase: 'refused', error: expect.objectContaining({ message: 'A run is already in progress.' }) })
  t.answerHttp(() => ({ status: 403, body: { error: 'x', code: 'person_required' } }))
  const refused = await run.start()
  expect(refused.phase).toBe('refused')
  expect(t.requests).toHaveLength(2)
  expect(new Set(ids(t)).size).toBe(2)
})
