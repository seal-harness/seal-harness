import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest, HttpResponse } from '../ports'
import { createLiveConnection } from '../stream/live'
import { openAsks, type OpenAsk } from './asks'

/** Ports whose HTTP replies the test releases, per method and path. */
function setup() {
  const fake = createFakePorts()
  const held = new Map<string, (r: HttpResponse) => void>()
  const sent: HttpRequest[] = []
  fake.ports.http = (req) => {
    sent.push(req)
    return new Promise((resolve) => held.set(`${req.method} ${req.path}`, resolve))
  }
  const reply = (key: string, body: unknown, status = 200) => {
    const r = held.get(key)
    if (!r) throw new Error(`no request ${key}; have ${[...held.keys()].join(', ')}`)
    held.delete(key)
    r({ status, body })
  }
  const live = createLiveConnection(fake.ports, 'ws://gw/')
  const socket = fake.lastSocket()
  socket.open()
  const settle = () => new Promise((done) => setTimeout(done))
  return { ...fake, live, socket, reply, sent, settle }
}

const question = (id: string, text: string, options: string[] = [], kind = 'ask_human') => ({
  id,
  kind,
  question: text,
  createdAt: '2026-11-30T14:02:00Z',
  ...(options.length ? { options: options.map((label) => ({ label, description: null })) } : {}),
})

const askFrame = (sessionId: string, id: string, text: string, kind = 'ask_human') =>
  ({ type: 'ask', sessionId, ask: { id, kind, question: text, options: [{ label: 'Yes' }] } })

const resolvedFrame = (sessionId: string, id: string) =>
  ({ type: 'ask_resolved', sessionId, ask: { id, resolution: 'answered' } })

/** Opens the asks and keeps them subscribed, as the page does. */
function open(s: ReturnType<typeof setup>, sessionId = 'a') {
  const asks = openAsks(s.ports, sessionId, s.live)
  const off = asks.subscribe(() => {})
  return { asks, off }
}

const ids = (list: readonly OpenAsk[]) => list.map((a) => a.id)

it('shows the open questions loaded for its session, with their choices', async () => {
  const s = setup()
  const { asks } = open(s)
  expect(asks.get()).toEqual([])
  s.reply('GET /api/sessions/a/questions', [question('q1', 'Update the description?', ['Yes, update it', 'No, leave it'])])
  await s.settle()
  expect(asks.get()).toEqual([
    {
      id: 'q1',
      question: 'Update the description?',
      options: [{ label: 'Yes, update it' }, { label: 'No, leave it' }],
      answerable: true,
      state: { phase: 'idle' },
    },
  ])
})

it('follows question frames for its own session only', async () => {
  const s = setup()
  const { asks } = open(s)
  s.reply('GET /api/sessions/a/questions', [])
  await s.settle()
  s.socket.push(askFrame('b', 'other', 'Not for this page'))
  s.socket.push(askFrame('a', 'q2', 'Which branch?'))
  expect(ids(asks.get())).toEqual(['q2'])
  s.socket.push(resolvedFrame('a', 'q2'))
  expect(asks.get()).toEqual([])
})

it('a question resolved before the list arrives is not brought back by it', async () => {
  const s = setup()
  const { asks } = open(s)
  s.socket.push(resolvedFrame('a', 'q1'))
  s.reply('GET /api/sessions/a/questions', [question('q1', 'Stale?'), question('q2', 'Still open?')])
  await s.settle()
  expect(ids(asks.get())).toEqual(['q2'])
})

it('an approval is shown but can never be answered here', async () => {
  const s = setup()
  const { asks } = open(s)
  s.reply('GET /api/sessions/a/questions', [question('g1', 'Run rm -rf build?', [], 'gate')])
  await s.settle()
  expect(asks.get()).toMatchObject([{ id: 'g1', answerable: false, options: [] }])
})

it('loads once, and stops following frames when nothing listens', async () => {
  const s = setup()
  const { asks, off } = open(s)
  off()
  asks.subscribe(() => {})
  expect(s.sent.filter((r) => r.path.endsWith('/questions'))).toHaveLength(1)
  s.reply('GET /api/sessions/a/questions', [])
  await s.settle()
  const shown = asks.get()
  const quiet = openAsks(s.ports, 'a', s.live)
  s.socket.push(askFrame('a', 'q3', 'Unheard?'))
  expect(quiet.get()).toEqual([])
  expect(asks.get()).not.toBe(shown)
})
