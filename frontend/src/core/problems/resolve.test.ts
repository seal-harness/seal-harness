import { createFakePorts } from '../connection/fakePorts'
import { createResolve } from './resolve'

const item = {
  id: 'p_1', state: 'resolved', source: { kind: 'session', id: 's1', label: null, available: true },
  cause: { code: 'provider-error', headline: 'x' }, startedBy: 'web', firstAt: '2026-11-30T10:00:00Z',
  lastAt: '2026-11-30T10:00:00Z', count: 1, sessionId: 's1', entryId: null, ref: 'r', providerType: 'ollama',
  detail: null, resolved: { at: '2026-11-30T11:00:00Z', how: 'marked' }, reopenedAfter: null,
}

it('asks Seal once per click and ends done, also when another tab resolved it first', async () => {
  const t = createFakePorts()
  let answer: (v: { status: number; body: unknown }) => void = () => {}
  t.answerHttp(() => new Promise((resolve) => { answer = resolve }))
  const r = createResolve(t.ports, 'p_1')
  const first = r.start()
  void r.start()
  answer({ status: 200, body: { already: true, version: 3, item } })
  expect((await first).phase).toBe('done')
  expect(t.requests.map((q) => [q.method, q.path])).toEqual([['POST', '/api/problems/p_1/resolve']])
})

it("says in Seal's words when it refuses a caller that isn't a signed-in person", async () => {
  const t = createFakePorts()
  t.answerHttp(() => ({ status: 403, body: { error: 'raw words', code: 'person_required' } }))
  const r = createResolve(t.ports, 'p_1')
  expect(await r.start()).toEqual({
    phase: 'refused',
    error: expect.objectContaining({ message: "Seal refused this: this browser isn't allowed to mark problems as resolved." }),
  })
})

it('a request with no answer is unknown, not failed', async () => {
  const t = createFakePorts()
  t.answerHttp(() => Promise.reject(new Error('network')))
  const r = createResolve(t.ports, 'p_1')
  expect((await r.start()).phase).toBe('unknown')
})
