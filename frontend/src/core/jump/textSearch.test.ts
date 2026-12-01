import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest, HttpResponse } from '../ports'
import { createTextSearch, DEBOUNCE_MS } from './textSearch'

const info = (id: string) => ({
  id, agent: null, model: 'm', runtime: 'r', channel: null, channelUserId: null, repoUrl: null, description: id,
  autoSummary: null, firstMessageSnippet: null, createdAt: '2026-11-30T10:00:00Z', lastActive: '2026-11-30T10:00:00Z', tokensUsed: null, tokensTotal: null, lastEntryId: null, lastEntryAt: null,
})

function setup() {
  const f = createFakePorts()
  const asked: { q: string; answer: (r: HttpResponse) => void }[] = []
  f.ports.http = (req: HttpRequest) => new Promise((answer) => asked.push({ q: new URL(req.path, 'http://x').searchParams.get('q')!, answer }))
  const t = createTextSearch(f.ports)
  const settle = () => new Promise((d) => setTimeout(d))
  return { ...f, asked, t, settle }
}

it('asks once, after typing pauses, for the text typed last', () => {
  const { t, asked, advance } = setup()
  for (const q of ['d', 'de', 'dep', 'depl', 'deploy']) { t.set(q); advance(100) }
  expect(asked).toHaveLength(0)
  advance(DEBOUNCE_MS)
  expect(asked.map((a) => a.q)).toEqual(['deploy'])
  expect(t.get().phase).toBe('waiting')
})

it('does not ask for fewer than two characters', () => {
  const { t, asked, advance } = setup()
  t.set(' a ')
  advance(DEBOUNCE_MS * 2)
  expect(asked).toHaveLength(0)
  expect(t.get()).toEqual({ query: 'a', phase: 'idle', matches: [] })
})

it('a late answer for older text never replaces the newer one', async () => {
  const { t, asked, advance, settle } = setup()
  t.set('alpha'); advance(DEBOUNCE_MS)
  t.set('beta'); advance(DEBOUNCE_MS)
  asked[1]!.answer({ status: 200, body: [{ session: info('b'), archived: false, excerpt: 'beta here' }] })
  await settle()
  asked[0]!.answer({ status: 200, body: [{ session: info('a'), archived: false, excerpt: 'alpha here' }] })
  await settle()
  expect(t.get()).toMatchObject({ query: 'beta', phase: 'ready', matches: [{ excerpt: 'beta here' }] })
})

it('a failed answer says so; closing ignores what comes after', async () => {
  const { t, asked, advance, settle } = setup()
  t.set('gamma'); advance(DEBOUNCE_MS)
  asked[0]!.answer({ status: 500, body: null })
  await settle()
  expect(t.get().phase).toBe('failed')
  t.set('delta')
  t.close()
  advance(DEBOUNCE_MS)
  expect(asked).toHaveLength(1)
})
