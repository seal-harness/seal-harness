import { decodeFrame, focusMessage } from './stream'

const entry = {
  id: 'streaming',
  turnText: 'Hi. Hi again',
  timestamp: '',
  direction: 'response',
  payload: { content: [{ type: 'text', text: 'Hi again' }] },
  harness: null,
  model: null,
  channel: null,
  userId: null,
  internal: null,
  raw: '',
}
const j = (v: unknown) => JSON.stringify(v)

it('decodes the frames the gateway sends today', () => {
  // Taken from a real run.
  expect(decodeFrame('{"protocolVersion":"v1","serverStartedAt":"2026-11-30T18:33:33.491Z","type":"hello"}')).toEqual({
    type: 'hello',
    serverStartedAt: '2026-11-30T18:33:33.491Z',
  })
  expect(
    decodeFrame(
      j({
        archivedSessions: [],
        recentSessions: [{ id: '20261130-183333-627', model: 'llama3.2' }],
        tabSessions: [],
        tabs: [],
        thinkingSessionIds: [],
        type: 'lists',
      }),
    ),
  ).toMatchObject({ type: 'lists', recentSessions: [{ id: '20261130-183333-627' }] })
  expect(
    decodeFrame('{"activity":{"kind":"harness-status","status":"thinking"},"sessionId":"s1","type":"activity"}'),
  ).toEqual({ type: 'activity', sessionId: 's1', activity: { kind: 'harness-status', status: 'thinking' } })

  expect(decodeFrame(j({ type: 'entry-update', sessionId: 's1', entry }))).toMatchObject({
    type: 'entry-update',
    entry: { id: 'streaming' },
    turnText: 'Hi. Hi again',
  })
  expect(
    decodeFrame(j({ type: 'ask', sessionId: 's1', ask: { id: 'q1', question: 'Run it?', options: [{ label: 'Yes' }], kind: 'gate' } })),
  ).toEqual({ type: 'ask', sessionId: 's1', ask: { id: 'q1', question: 'Run it?', options: [{ label: 'Yes' }], kind: 'gate' } })
  expect(decodeFrame(j({ type: 'ask_resolved', sessionId: 's1', ask: { id: 'q1', resolution: 'answered' } }))).toEqual({
    type: 'ask_resolved',
    sessionId: 's1',
    askId: 'q1',
    resolution: 'answered',
  })
  expect(decodeFrame('{"type":"skills-changed"}')).toEqual({ type: 'changed', what: 'skills' })
  expect(decodeFrame('{"type":"error","message":"unknown op"}')).toEqual({ type: 'error', code: null, message: 'unknown op' })
})

it('ignores unknown and damaged frames without throwing', () => {
  for (const text of [
    'not json',
    '[1,2]',
    '{"type":"something-new","sessionId":"s1"}',
    '{"type":"activity","sessionId":"s1","activity":{"kind":"new-kind"}}',
    j({ type: 'entry', sessionId: 's1', entry: { ...entry, direction: 'up' } }),
    j({ type: 'entry', entry }),
    j({ type: 'entry-update', sessionId: 's1', entry: { ...entry, turnText: 3 } }),
    j({ type: 'entries-chunk', sessionId: 's1', entries: [entry, { id: 1 }], requestBefore: null }),
    j({ type: 'lists', tabs: [], recentSessions: [{}], archivedSessions: [], tabSessions: [] }),
  ]) {
    expect(decodeFrame(text)).toBeNull()
  }
})

it('builds the focus message the gateway reads', () => {
  expect(JSON.parse(focusMessage('s1'))).toEqual({ op: 'focus', sessionId: 's1' })
  expect(JSON.parse(focusMessage('s1', '7'))).toEqual({ op: 'focus', sessionId: 's1', since: '7' })
})

it('reads turn and needs-you activity, without any question text', () => {
  expect(decodeFrame('{"type":"activity","sessionId":"s1","activity":{"kind":"turn","turnId":"t_1","state":"ended","outcome":"stopped"}}'))
    .toMatchObject({ activity: { kind: 'turn', turnId: 't_1', state: 'ended', outcome: 'stopped' } })
  expect(decodeFrame('{"type":"activity","sessionId":"s1","activity":{"kind":"needs-you","questions":1,"approvals":0}}'))
    .toMatchObject({ activity: { kind: 'needs-you', questions: 1, approvals: 0 } })
  expect(decodeFrame('{"type":"activity","sessionId":"s1","activity":{"kind":"turn","turnId":"t_1","state":"odd","outcome":null}}')).toBeNull()
})
