import { createFakePorts } from '../connection/fakePorts'
import type { HttpRequest } from '../ports'
import { openAsks } from '../sessions/asks'
import { createSessionStatus } from '../sessions/status'
import { openTranscript } from '../transcript/session'
import { resetRenderersForTests } from '../transcript/rows'
import { createLiveConnection } from './live'
import { defaultSocketOptions } from '../connection/socket'
import { backoffDelay } from '../connection/backoff'

// How long the socket waits before its first retry, so a reconnect in a test
// needs no literal that a timing change would leave stale.
const RETRY1 = backoffDelay(0, defaultSocketOptions.backoff)

const said = (id: number) => ({
  id: String(id),
  timestamp: '2026-11-30T14:02:00Z',
  direction: id % 2 === 0 ? 'request' : 'response',
  payload:
    id % 2 === 0
      ? { messages: [{ role: 'user', content: [{ type: 'text', text: `message ${id}` }] }] }
      : { content: [{ type: 'text', text: `reply ${id}` }] },
  harness: null,
  model: null,
  convLen: null,
  channel: null,
  userId: null,
  internal: null,
  raw: '',
})
const upTo = (last: number) => Array.from({ length: last + 1 }, (_, i) => said(i))
const settle = () => new Promise((done) => setTimeout(done))

/** A gateway's HTTP side: the session's transcript, its state and its questions. */
function gateway() {
  const g = {
    last: 9,
    turn: null as null | { turnId: string; state: string; startedAt: string | null },
    questions: [] as { id: string; kind: string; question: string; options: null }[],
  }
  const answer = (req: HttpRequest) => {
    const path = req.path.split('?')[0]!
    const all = upTo(g.last)
    if (path.endsWith('/transcript')) return { status: 200, body: req.path.includes('limit=') ? all.slice(-50) : all }
    if (path.endsWith('/state')) return { status: 200, body: { turn: g.turn, questions: g.questions, live: null } }
    if (path.endsWith('/questions')) return { status: 200, body: g.questions }
    return { status: 404, body: null }
  }
  return { g, answer }
}

/** What a session page holds: its messages, its state and its open questions. */
function openPage(fake: ReturnType<typeof createFakePorts>) {
  const live = createLiveConnection(fake.ports, 'ws://gw/')
  const transcript = openTranscript(fake.ports, 's1', live)
  const status = createSessionStatus(fake.ports, live, 's1')
  const offStatus = status.follow()
  const asks = openAsks(fake.ports, 's1', live)
  const offAsks = asks.subscribe(() => {})
  const offTranscript = transcript.subscribe(() => {})
  const view = () => {
    const t = transcript.get()
    return {
      rows: t.phase === 'ready' ? t.rows.map((r) => ({ key: r.key, text: 'text' in r ? r.text : r.kind, streaming: r.streaming })) : t.phase,
      gap: t.phase === 'ready' ? t.gap : null,
      state: status.get().state,
      questions: asks.get().map((a) => a.id),
    }
  }
  return { live, view, older: () => transcript.loadOlder(), close: () => { offStatus(); offAsks(); offTranscript(); live.close() } }
}

beforeEach(() => resetRenderersForTests())

it('after a drop and a restart, the page ends up as a freshly opened page shows the session', async () => {
  const fake = createFakePorts()
  const { g, answer } = gateway()
  fake.answerHttp(answer)
  g.turn = { turnId: 't1', state: 'running', startedAt: null }
  const page = openPage(fake)
  const socket = fake.lastSocket()
  socket.open()
  socket.push({ type: 'hello', serverStartedAt: 'a', bootId: 'b1' })
  await settle()
  socket.push({ type: 'replay-end', sessionId: 's1', lastReplayedEntryId: null })
  socket.push({ type: 'activity', sessionId: 's1', seq: 1, activity: { kind: 'turn', turnId: 't1', state: 'running', outcome: null } })
  socket.push({ type: 'entry-update', sessionId: 's1', seq: 2, entry: { ...said(11), id: 'streaming', payload: { content: [{ type: 'text', text: 'Half a' }] } } })
  fake.flushFrames()
  expect(page.view().state.s).toBe('working')
  expect(page.view().rows).toContainEqual(expect.objectContaining({ streaming: true }))

  // While the page can't hear it: the gateway restarts, the turn dies,
  // a question opens and 59 entries are written, the last one the failure.
  socket.drop()
  g.turn = null
  g.questions = [{ id: 'q1', kind: 'ask_human', question: 'Merge?', options: null }]
  g.last = 68
  fake.advance(RETRY1)
  const next = fake.lastSocket()
  next.open()
  next.push({ type: 'hello', serverStartedAt: 'b', bootId: 'b2' })
  for (const e of upTo(68).slice(-50)) next.push({ type: 'entry', sessionId: 's1', entry: e })
  next.push({ type: 'replay-end', sessionId: 's1', lastReplayedEntryId: '68', resync: true })
  next.push({ type: 'sync', sessionId: 's1', bootId: 'b2', seq: 0, resync: true })
  for (let i = 0; i < 5; i++) await settle()
  fake.flushFrames()

  const fresh = createFakePorts()
  fresh.answerHttp(answer)
  const other = openPage(fresh)
  fresh.lastSocket().open()
  for (let i = 0; i < 5; i++) await settle()
  fresh.flushFrames()

  // Both show the whole session.
  page.older()
  other.older()
  for (let i = 0; i < 5; i++) await settle()
  expect(page.view()).toEqual(other.view())
  expect(page.view()).toMatchObject({ gap: 'none', state: { s: 'idle' }, questions: ['q1'] })
  page.close()
  other.close()
})
