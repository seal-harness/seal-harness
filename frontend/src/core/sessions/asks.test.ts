import { sendMessage } from '../api/sessions'
import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest, HttpResponse } from '../ports'
import { createLiveConnection } from '../stream/live'
import { approvalOf, CANCELLING, openAsks, type OpenAsk } from './asks'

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
      approval: null,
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

const gate = (id: string, tool: string, input: unknown) => question(id, `Allow ${tool} ${JSON.stringify(input)}? [y/N] `, [], 'gate')

it('an approval says which tool would run with what input', async () => {
  const s = setup()
  const { asks } = open(s)
  s.reply('GET /api/sessions/a/questions', [gate('g1', 'SHELL_EXEC', { command: 'rm -rf build' })])
  await s.settle()
  expect(asks.get()).toMatchObject([{ id: 'g1', options: [], approval: { tool: 'SHELL_EXEC', input: '{\n  "command": "rm -rf build"\n}' } }])
})

it('an approval of a tool that handles secrets shows nothing of its input', () => {
  expect(approvalOf('Allow SECRET_MANAGE {"action":"set","value":"hunter2"}? [y/N] ')).toEqual({ tool: 'SECRET_MANAGE', input: null })
})

it('an approval text of another shape is shown as it is', () => {
  expect(approvalOf('Allow this? ')).toEqual({ tool: 'a tool', input: 'Allow this?' })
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

it.each(['once', 'for_session', 'always', 'rejected'] as const)('an approval decided %s sends that scope, and goes once accepted', async (scope) => {
  const s = await asking([], 'gate')
  const done = s.asks.decide('q1', scope)
  expect(s.asks.get()[0]!.state).toEqual({ phase: 'sending', answer: scope })
  expect(s.sent[s.sent.length - 1]).toMatchObject({ method: 'POST', path: '/api/sessions/a/questions/q1/answer', body: { scope } })
  s.reply('POST /api/sessions/a/questions/q1/answer', { ok: true, accepted: true })
  await done
  expect(s.asks.get()).toEqual([])
})

it('an approval is never answered with text, and a question is never decided with a scope', async () => {
  const g = await asking([], 'gate')
  await g.asks.answer('q1', 'once')
  expect(g.sent.filter((r) => r.method === 'POST')).toEqual([])
  const q = await asking()
  await q.asks.decide('q1', 'always')
  expect(q.sent.filter((r) => r.method === 'POST')).toEqual([])
})

it('a failed decision keeps the approval open to decide again', async () => {
  const s = await asking([], 'gate')
  const done = s.asks.decide('q1', 'once')
  s.reply('POST /api/sessions/a/questions/q1/answer', { error: 'down' }, 503)
  await done
  expect(s.asks.get()).toMatchObject([{ id: 'q1', state: { phase: 'failed', message: 'down' } }])
  void s.asks.decide('q1', 'rejected')
  expect(s.sent.filter((r) => r.method === 'POST')).toHaveLength(2)
})

it('several approvals open at once are each decided on their own', async () => {
  const s = setup()
  const { asks } = open(s)
  s.reply('GET /api/sessions/a/questions', [gate('g1', 'SHELL_EXEC', { command: 'ls' }), gate('g2', 'FILE_WRITE', { path: 'a.txt' })])
  await s.settle()
  const done = asks.decide('g2', 'for_session')
  expect(asks.get().map((a) => a.state.phase)).toEqual(['idle', 'sending'])
  s.reply('POST /api/sessions/a/questions/g2/answer', { ok: true, accepted: true })
  await done
  expect(ids(asks.get())).toEqual(['g1'])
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

it('Cancel closes the question on the server; the card goes once it is cancelled', async () => {
  const s = await asking()
  const done = s.asks.cancel('q1')
  expect(s.asks.get()[0]!.state).toEqual({ phase: 'sending', answer: CANCELLING })
  s.reply('POST /api/sessions/a/questions/q1/cancel', { ok: true, cancelled: true })
  await done
  expect(s.asks.get()).toEqual([])
})

it('Cancel on a question that was no longer open says so; a failed one keeps it open', async () => {
  const s = await asking()
  const done = s.asks.cancel('q1')
  s.reply('POST /api/sessions/a/questions/q1/cancel', { ok: true, cancelled: false })
  await done
  expect(s.asks.get()[0]!.state).toEqual({ phase: 'closed' })

  const t = await asking()
  const failed = t.asks.cancel('q1')
  t.reply('POST /api/sessions/a/questions/q1/cancel', { error: 'nope' }, 500)
  await failed
  expect(t.asks.get()[0]!.state.phase).toBe('failed')
})
