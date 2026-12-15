import { createFakePorts } from '../connection/fakePorts'
import { createLiveConnection } from './live'
import { defaultSocketOptions } from '../connection/socket'
import { backoffDelay } from '../connection/backoff'

// How long the socket waits before its first retry: advancing this makes a
// reconnect happen, without a literal that a timing change would leave stale.
const RETRY1 = backoffDelay(0, defaultSocketOptions.backoff)

const entry = (id: string, direction: 'request' | 'response', text: string) => ({
  id,
  timestamp: '',
  direction,
  payload: { content: [{ type: 'text', text }] },
  harness: null,
  model: null,
  channel: null,
  userId: null,
  internal: null,
  convLen: null,
  raw: '',
})

function setup() {
  const fake = createFakePorts()
  const live = createLiveConnection(fake.ports, 'ws://gw/stream')
  return { ...fake, live }
}

it('focuses the open session, and again after a reconnect from the newest entry', () => {
  const t = setup()
  const s = t.live.openSession('s1', '4')
  t.lastSocket().open()
  expect(t.lastSocket().sent.map((m) => JSON.parse(m))).toEqual([{ op: 'focus', sessionId: 's1', since: '4' }])

  t.lastSocket().push({ type: 'entry', sessionId: 's1', entry: entry('5', 'request', 'hi') })
  t.lastSocket().drop()
  t.advance(RETRY1)
  t.lastSocket().open()
  expect(JSON.parse(t.lastSocket().sent[0]!)).toEqual({ op: 'focus', sessionId: 's1', since: '5' })
  t.flushFrames()
  expect(s.get().entries.map((e) => e.id)).toEqual(['5'])
})

it('publishes many frames once per drawn frame, and nothing for other sessions', () => {
  const t = setup()
  const s = t.live.openSession('s1')
  t.live.addEntries('s1', [entry('0', 'request', 'hi')])
  t.flushFrames()
  const first = s.get().entries[0]
  let publishes = 0
  s.subscribe(() => publishes++)
  t.lastSocket().open()

  t.lastSocket().push({ type: 'entry', sessionId: 's2', entry: entry('9', 'request', 'elsewhere') })
  t.lastSocket().push({ type: 'something-new', sessionId: 's1' })
  expect(t.pendingFrames()).toBe(0)

  let text = ''
  for (let i = 0; i < 50; i++) {
    text += 'x'
    t.lastSocket().push({ type: 'entry-update', sessionId: 's1', entry: entry('streaming', 'response', text) })
  }
  expect(publishes).toBe(0)
  t.flushFrames()
  expect(publishes).toBe(1)
  expect(s.get().live?.text).toBe(text)
  expect(s.get().entries[0]).toBe(first)
})

const settle = () => new Promise((r) => setTimeout(r, 0))
const ids = (from: number, to: number) => Array.from({ length: to - from + 1 }, (_, i) => String(from + i))
const loads = (t: ReturnType<typeof setup>) => t.requests.filter((r) => r.path.includes('/transcript'))
const sent = (t: ReturnType<typeof setup>) => t.lastSocket().sent.map((m) => JSON.parse(m) as Record<string, unknown>)

/** A gateway whose transcript holds entries `0..last`, answering the newest 50 or all. */
function transcriptOf(t: ReturnType<typeof setup>, last: () => number) {
  t.answerHttp((req) => {
    if (req.path.endsWith('/state')) return { status: 200, body: { turn: null } }
    const all = ids(0, last()).map((id) => entry(id, Number(id) % 2 === 0 ? 'request' : 'response', `m${id}`))
    return { status: 200, body: req.path.endsWith('?limit=50') ? all.slice(-50) : all }
  })
}

it('after a reconnect, sends its position, and reloads every missed entry once when told to resync', async () => {
  const t = setup()
  let last = 9
  transcriptOf(t, () => last)
  t.live.addEntries('s1', ids(0, 9).map((id) => entry(id, 'request', `m${id}`)))
  const s = t.live.openSession('s1', '9')
  t.lastSocket().open()
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b1' })
  t.lastSocket().push({ type: 'replay-end', sessionId: 's1', lastReplayedEntryId: null })
  t.lastSocket().push({ type: 'activity', sessionId: 's1', seq: 7, activity: { kind: 'harness-status', status: 'idle' } })

  // Eighty entries arrive while the stream is down; the replay can only hold the newest 50.
  t.lastSocket().drop()
  last = 89
  t.advance(RETRY1)
  t.lastSocket().open()
  expect(sent(t)[0]).toEqual({ op: 'focus', sessionId: 's1', since: '9', bootId: 'b1', afterSeq: 7 })
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b1' })
  for (const id of ids(40, 89)) t.lastSocket().push({ type: 'entry', sessionId: 's1', entry: entry(id, 'request', `m${id}`) })
  t.lastSocket().push({ type: 'replay-end', sessionId: 's1', lastReplayedEntryId: '89', resync: true })
  t.lastSocket().push({ type: 'sync', sessionId: 's1', bootId: 'b1', seq: 170, resync: true })
  t.flushFrames()
  expect(s.get().gap).toBe('loading')
  expect(t.live.catchingUp.get()).toBe(true)

  await settle()
  t.flushFrames()
  expect(loads(t).map((r) => r.path)).toEqual(['/api/sessions/s1/transcript?limit=50', '/api/sessions/s1/transcript'])
  expect(s.get().entries.map((e) => e.id)).toEqual(ids(0, 89))
  expect(s.get().gap).toBe('none')
  expect(t.live.catchingUp.get()).toBe(false)

  // Numbered events go on from the sync's number.
  t.lastSocket().push({ type: 'entry', sessionId: 's1', seq: 171, entry: entry('90', 'request', 'm90') })
  await settle()
  expect(loads(t)).toHaveLength(2)
})

it('a skipped event number reloads once, even when more are skipped while it loads', async () => {
  const t = setup()
  transcriptOf(t, () => 5)
  t.live.addEntries('s1', ids(0, 2).map((id) => entry(id, 'request', `m${id}`)))
  const s = t.live.openSession('s1')
  t.lastSocket().open()
  t.lastSocket().push({ type: 'replay-end', sessionId: 's1', lastReplayedEntryId: null })
  t.lastSocket().push({ type: 'entry', sessionId: 's1', seq: 1, entry: entry('3', 'request', 'm3') })
  t.lastSocket().push({ type: 'activity', sessionId: 's1', seq: 2, activity: { kind: 'harness-status', status: 'thinking' } })
  expect(loads(t)).toHaveLength(0)
  t.lastSocket().push({ type: 'activity', sessionId: 's1', seq: 5, activity: { kind: 'harness-status', status: 'idle' } })
  t.lastSocket().push({ type: 'activity', sessionId: 's1', seq: 9, activity: { kind: 'harness-status', status: 'idle' } })
  // Another session's numbers are not this one's.
  t.lastSocket().push({ type: 'activity', sessionId: 's2', seq: 50, activity: { kind: 'harness-status', status: 'idle' } })
  await settle()
  t.flushFrames()
  expect(loads(t)).toHaveLength(1)
  expect(s.get().entries.map((e) => e.id)).toEqual(ids(0, 5))
})

it('a restarted server reloads the session; a failed reload says so and can be tried again', async () => {
  const t = setup()
  t.answerHttp(() => ({ status: 500, body: { error: 'down' } }))
  t.live.addEntries('s1', [entry('0', 'request', 'm0')])
  const s = t.live.openSession('s1', '0')
  t.lastSocket().open()
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b1' })
  t.lastSocket().drop()
  t.advance(RETRY1)
  t.lastSocket().open()
  // No event was numbered yet, so the focus has no position to send.
  expect(sent(t)[0]).toEqual({ op: 'focus', sessionId: 's1', since: '0' })
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b2' })
  await settle()
  t.flushFrames()
  expect(loads(t)).toHaveLength(1)
  expect(s.get().gap).toBe('failed')

  transcriptOf(t, () => 3)
  t.live.reloadSession('s1')
  await settle()
  t.flushFrames()
  expect(s.get().gap).toBe('none')
  expect(s.get().entries.map((e) => e.id)).toEqual(ids(0, 3))
})

it("after switching sessions, a reconnect doesn't send the first session's position for the second", () => {
  const t = setup()
  t.live.openSession('a')
  t.lastSocket().open()
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b1' })
  t.lastSocket().push({ type: 'activity', sessionId: 'a', seq: 40, activity: { kind: 'harness-status', status: 'idle' } })
  t.live.openSession('b')
  t.lastSocket().drop()
  t.advance(RETRY1)
  t.lastSocket().open()
  // b has nothing of its own yet, so it is asked for from its first event.
  expect(sent(t)[0]).toEqual({ op: 'focus', sessionId: 'b', bootId: 'b1', afterSeq: 0 })
})

it('a session opened with no entries asks where its events stand, so an entry stored before the focus still arrives', async () => {
  const t = setup()
  // The first message was stored (and sent to whoever followed the session) before this page focused it.
  transcriptOf(t, () => 0)
  const s = t.live.openSession('s1')
  t.lastSocket().open()
  expect(sent(t)[0]).toEqual({ op: 'focus', sessionId: 's1', afterSeq: 0 })
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b1' })
  t.lastSocket().push({ type: 'sync', sessionId: 's1', bootId: 'b1', seq: 4, resync: true })
  await settle()
  t.flushFrames()
  expect(s.get().entries.map((e) => e.id)).toEqual(['0'])
  // From here on the numbers are followed as usual.
  t.lastSocket().push({ type: 'entry', sessionId: 's1', seq: 5, entry: entry('1', 'response', 'r1') })
  await settle()
  t.flushFrames()
  expect(loads(t)).toHaveLength(1)
  expect(s.get().entries.map((e) => e.id)).toEqual(['0', '1'])
})

it('a session opened with no entries and no events since the restart loads nothing more', async () => {
  const t = setup()
  transcriptOf(t, () => -1)
  t.lastSocket().open()
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b1' })
  t.live.openSession('s1')
  expect(sent(t)[0]).toEqual({ op: 'focus', sessionId: 's1', bootId: 'b1', afterSeq: 0 })
  t.lastSocket().push({ type: 'sync', sessionId: 's1', bootId: 'b1', seq: 0, resync: false })
  await settle()
  expect(loads(t)).toHaveLength(0)
})

it("a failed turn's failure entry, which the stream never sends, is loaded once the turn has ended", async () => {
  const t = setup()
  const failure = { ...entry('h-1f', 'request', ''), payload: { failure: { headline: 'the provider returned an error', ref: '42' } } }
  let stored: unknown[] = [entry('0', 'request', 'm0')]
  t.answerHttp(() => ({ status: 200, body: stored }))
  t.live.addEntries('s1', [entry('0', 'request', 'm0')])
  const s = t.live.openSession('s1', '0')
  t.lastSocket().open()
  t.lastSocket().push({ type: 'replay-end', sessionId: 's1', lastReplayedEntryId: null })
  t.lastSocket().push({ type: 'activity', sessionId: 's1', seq: 1, activity: { kind: 'turn-error', headline: 'the provider returned an error', ref: '42', timestamp: null } })
  await settle()
  // Said before the entry is written, so nothing is loaded yet.
  expect(loads(t)).toHaveLength(0)
  stored = [...stored, failure]
  t.lastSocket().push({ type: 'activity', sessionId: 's1', seq: 2, activity: { kind: 'turn', turnId: 't1', state: 'ended', outcome: 'failed' } })
  await settle()
  t.flushFrames()
  expect(loads(t)).toHaveLength(1)
  expect(s.get().entries.map((e) => e.id)).toEqual(['0', 'h-1f'])
  expect(s.get().gap).toBe('none')
  // A turn that completed sent its entries itself.
  t.lastSocket().push({ type: 'activity', sessionId: 's1', seq: 3, activity: { kind: 'turn', turnId: 't2', state: 'ended', outcome: 'completed' } })
  await settle()
  expect(loads(t)).toHaveLength(1)
})

it('one reconnect loads the session once, however many signals say to and however late they come', async () => {
  const t = setup()
  transcriptOf(t, () => 3)
  t.live.addEntries('s1', [entry('0', 'request', 'm0')])
  const s = t.live.openSession('s1', '0')
  t.lastSocket().open()
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b1' })
  t.lastSocket().push({ type: 'replay-end', sessionId: 's1', lastReplayedEntryId: null })
  t.lastSocket().drop()
  t.advance(RETRY1)
  t.lastSocket().open()
  // The reconnect has no position to send, so it loads at once; that load is done
  // before the hello says the server restarted, and before the replay says to resync.
  await settle()
  t.flushFrames()
  expect(loads(t)).toHaveLength(1)
  expect(s.get().gap).toBe('none')
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b2' })
  t.lastSocket().push({ type: 'replay-end', sessionId: 's1', lastReplayedEntryId: null, resync: true })
  await settle()
  t.flushFrames()
  expect(loads(t)).toHaveLength(1)
  expect(s.get().entries.map((e) => e.id)).toEqual(ids(0, 3))
  // Opening the session again asks afresh.
  t.live.openSession('s1', '3')
  t.lastSocket().push({ type: 'replay-end', sessionId: 's1', lastReplayedEntryId: null, resync: true })
  await settle()
  expect(loads(t)).toHaveLength(2)
})

it('keeps what the server says it can do, from its latest hello', () => {
  const t = setup()
  expect(t.live.features.get()).toBeNull()
  t.lastSocket().open()
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b1', features: ['seq', 'fork'] })
  expect(t.live.features.get()).toEqual(['seq', 'fork'])
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b1' })
  expect(t.live.features.get()).toEqual([])
})

it('asks for shortened tool results once the server offers them, and remembers that for the next page', () => {
  const t = setup()
  t.live.openSession('s1', '4')
  t.lastSocket().open()
  expect(sent(t)).toEqual([{ op: 'focus', sessionId: 's1', since: '4' }])
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b1', features: ['seq', 'previews'] })
  // Asked again with the size alone: nothing is replayed twice.
  expect(sent(t)[1]).toEqual({ op: 'focus', sessionId: 's1', previewBytes: 16384 })
  expect(t.live.previews()).toBe(true)

  t.lastSocket().drop()
  t.advance(RETRY1)
  t.lastSocket().open()
  expect(sent(t)[0]).toMatchObject({ op: 'focus', sessionId: 's1', previewBytes: 16384 })
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b1', features: ['seq', 'previews'] })
  expect(sent(t)).toHaveLength(1)

  const next = createLiveConnection(t.ports, 'ws://gw/stream')
  expect(next.previews()).toBe(true)
})

it('a server that does not offer them gets no size, and whole results', async () => {
  const t = setup()
  t.answerHttp(() => ({ status: 200, body: [] }))
  t.live.openSession('s1')
  t.lastSocket().open()
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b1', features: ['seq'] })
  expect(sent(t).every((m) => !('previewBytes' in m))).toBe(true)
  expect(t.live.previews()).toBe(false)
})

it('keeps what the server offers from its latest hello, for pages opened later', () => {
  const t = setup()
  expect(t.live.features.get()).toBeNull()
  t.lastSocket().open()
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b1', features: ['seq', 'fork'] })
  expect(t.live.features.get()).toEqual(['seq', 'fork'])
  t.lastSocket().drop()
  t.advance(RETRY1)
  t.lastSocket().open()
  t.lastSocket().push({ type: 'hello', serverStartedAt: 't', bootId: 'b1' })
  expect(t.live.features.get()).toEqual([])
})
