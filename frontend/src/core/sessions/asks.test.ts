import { sendMessage } from '../api/sessions'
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

/** One question open and shown. */
async function asking(options: string[] = ['Blue', 'Green'], kind = 'ask_human') {
  const s = setup()
  const { asks } = open(s)
  s.reply('GET /api/sessions/a/questions', [question('q1', 'Which colour?', options, kind)])
  await s.settle()
  return { ...s, asks }
}

it('a choice answers that question with its label, and the card goes once accepted', async () => {
  const s = await asking()
  const done = s.asks.answer('q1', 'Green')
  expect(s.asks.get()[0]!.state).toEqual({ phase: 'sending', answer: 'Green' })
  const post = s.sent[s.sent.length - 1]!
  expect(post).toMatchObject({ method: 'POST', path: '/api/sessions/a/questions/q1/answer', body: { answer: 'Green' } })
  s.reply('POST /api/sessions/a/questions/q1/answer', { ok: true, accepted: true })
  await done
  expect(s.asks.get()).toEqual([])
})

it('an answer the server did not accept says the question is no longer open', async () => {
  const s = await asking()
  const done = s.asks.answer('q1', 'Blue')
  s.reply('POST /api/sessions/a/questions/q1/answer', { ok: true, accepted: false })
  await done
  expect(s.asks.get()).toMatchObject([{ id: 'q1', state: { phase: 'closed' } }])
})

it('a failed answer keeps the question open to try again', async () => {
  const s = await asking()
  const done = s.asks.answer('q1', 'Blue')
  s.reply('POST /api/sessions/a/questions/q1/answer', { error: 'down' }, 503)
  await done
  expect(s.asks.get()).toMatchObject([{ id: 'q1', state: { phase: 'failed', message: 'down' } }])
  void s.asks.answer('q1', 'Blue')
  expect(s.sent.filter((r) => r.method === 'POST')).toHaveLength(2)
})

it('a second answer while one is being sent sends nothing', async () => {
  const s = await asking()
  void s.asks.answer('q1', 'Blue')
  void s.asks.answer('q1', 'Green')
  expect(s.sent.filter((r) => r.method === 'POST')).toHaveLength(1)
})

it('an approval is never answered from here', async () => {
  const s = await asking([], 'gate')
  await s.asks.answer('q1', 'once')
  expect(s.sent.filter((r) => r.method === 'POST')).toEqual([])
})

it('with a question open, message-box text goes to the send route as a queued message, never to the answer route', async () => {
  const s = await asking()
  void sendMessage(s.ports, 'a', 'Blue')
  expect(s.sent.filter((r) => r.method === 'POST')).toEqual([
    expect.objectContaining({ path: '/api/sessions/a/send', body: { message: 'Blue', mode: 'queue' } }),
  ])
  expect(s.asks.get()).toMatchObject([{ id: 'q1', state: { phase: 'idle' } }])
})

it('catching up replaces the list with the server’s, keeping a question that arrived meanwhile', async () => {
  const fake = createFakePorts()
  let push!: (f: unknown) => void
  let catchUp!: (id: string) => void
  const live = {
    onFrame: (fn: (f: unknown) => void) => ((push = fn), () => {}),
    onCatchUp: (fn: (id: string) => void) => ((catchUp = fn), () => {}),
  } as unknown as Parameters<typeof openAsks>[2]
  let lists: unknown[][] = [[question('q1', 'Old?')]]
  fake.ports.http = async () => ({ status: 200, body: lists.shift() ?? [] })
  const asks = openAsks(fake.ports, 's1', live)
  asks.subscribe(() => {})
  await new Promise((r) => setTimeout(r))
  expect(asks.get().map((a) => a.id)).toEqual(['q1'])

  // While disconnected q1 was answered elsewhere and q2 opened; q3 arrives during the read.
  lists = [[question('q2', 'New?')]]
  catchUp('other')
  catchUp('s1')
  push(askFrame('s1', 'q3', 'Newest?'))
  await new Promise((r) => setTimeout(r))
  expect(asks.get().map((a) => a.id)).toEqual(['q3', 'q2'])
})

const needsYouFrame = (sessionId: string, questions: number, approvals = 0) =>
  ({ type: 'activity', sessionId, activity: { kind: 'needs-you', questions, approvals } })

it('a question asked before the live focus reached the session is shown once the session says it waits on one', async () => {
  const s = setup()
  const { asks } = open(s)
  // The list was read before the question was asked, and its `ask` frame went to another session's focus.
  s.reply('GET /api/sessions/a/questions', [])
  await s.settle()
  s.socket.push(needsYouFrame('b', 1))
  expect(s.sent.filter((r) => r.path.endsWith('/questions'))).toHaveLength(1)
  s.socket.push(needsYouFrame('a', 1))
  s.reply('GET /api/sessions/a/questions', [question('q1', 'Which branch?', ['main', 'develop'])])
  await s.settle()
  expect(ids(asks.get())).toEqual(['q1'])
  // A count no higher than what is shown reads nothing again; closing is left to `ask_resolved`.
  s.socket.push(needsYouFrame('a', 1))
  s.socket.push(needsYouFrame('a', 0))
  expect(s.sent.filter((r) => r.path.endsWith('/questions'))).toHaveLength(2)
  expect(ids(asks.get())).toEqual(['q1'])
})
