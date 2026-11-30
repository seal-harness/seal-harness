import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest, HttpResponse } from '../ports'
import { resetRenderersForTests } from './rows'
import { openTranscript } from './session'

const said = (id: string, text: string) => ({
  id,
  timestamp: '2026-11-30T14:02:00Z',
  direction: 'request',
  payload: { messages: [{ role: 'user', content: [{ type: 'text', text }] }] },
  harness: null,
  model: null,
  convLen: null,
  channel: null,
  userId: null,
  internal: null,
  raw: '',
})

/** Ports whose HTTP replies are released by the test, per path. */
function heldPorts() {
  const fake = createFakePorts()
  const held = new Map<string, (r: HttpResponse) => void>()
  fake.ports.http = (req: HttpRequest) => new Promise((resolve) => held.set(req.path.split('?')[0]!, resolve))
  const answer = (path: string, body: unknown, status = 200) => held.get(path)!({ status, body })
  return { ...fake, answer }
}

const settle = () => new Promise((done) => setTimeout(done))
function texts(t: ReturnType<typeof openTranscript>): string[] {
  const v = t.get()
  return v.phase === 'ready' ? v.rows.map((r) => r.text) : []
}

beforeEach(() => resetRenderersForTests())

it('two sessions answered in reverse order each keep their own messages', async () => {
  const { ports, answer } = heldPorts()
  const a = openTranscript(ports, 'a')
  const b = openTranscript(ports, 'b')
  answer('/api/sessions/b/transcript', [said('0', 'for b')])
  await settle()
  answer('/api/sessions/a/transcript', [said('0', 'for a')])
  await settle()
  expect(texts(a)).toEqual(['for a'])
  expect(texts(b)).toEqual(['for b'])
})

it('is loading until the first answer, then empty when the session has no messages', async () => {
  const { ports, answer } = heldPorts()
  const t = openTranscript(ports, 'a')
  expect(t.get()).toEqual({ phase: 'loading' })
  answer('/api/sessions/a/transcript', [])
  await settle()
  expect(t.get()).toEqual({ phase: 'ready', rows: [] })
})

it('a damaged body ends as failed, Try again loads again, and a later damaged body changes no rows', async () => {
  const { ports, answer } = heldPorts()
  const t = openTranscript(ports, 'a')
  answer('/api/sessions/a/transcript', '<html>proxy error</html>')
  await settle()
  expect(t.get()).toMatchObject({ phase: 'failed' })

  t.retry()
  expect(t.get()).toEqual({ phase: 'loading' })
  answer('/api/sessions/a/transcript', [said('0', 'hello')])
  await settle()
  const shown = t.get()
  expect(texts(t)).toEqual(['hello'])

  t.retry()
  answer('/api/sessions/a/transcript', { not: 'a list' })
  await settle()
  expect(t.get()).toBe(shown)
})
