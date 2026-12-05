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
    bootId: null,
  })
  expect(
    decodeFrame(
      j({
        archivedSessions: [],
        recentSessions: [{ id: '20261130-183333-627', model: 'llama3.2' }],
        tabSessions: [],
        tabs: [],
        workingSessionIds: [],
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
  expect(decodeFrame('{"type":"access-changed"}')).toEqual({ type: 'changed', what: 'access' })
  expect(decodeFrame('{"type":"schedules-changed"}')).toEqual({ type: 'changed', what: 'schedules' })
  expect(decodeFrame('{"type":"attachments-changed"}')).toEqual({ type: 'changed', what: 'attachments' })
  expect(decodeFrame('{"type":"channels-changed"}')).toEqual({ type: 'changed', what: 'channels' })
  expect(decodeFrame('{"type":"secrets-changed"}')).toEqual({ type: 'changed', what: 'secrets' })
  expect(decodeFrame('{"type":"providers-changed"}')).toEqual({ type: 'changed', what: 'providers' })
  expect(decodeFrame('{"type":"machines-changed"}')).toEqual({ type: 'changed', what: 'machines' })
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
  expect(JSON.parse(focusMessage('s1', '7', { bootId: 'b1', afterSeq: 41 }))).toEqual({
    op: 'focus',
    sessionId: 's1',
    since: '7',
    bootId: 'b1',
    afterSeq: 41,
  })
})

it('reads the restart id, event numbers, the sync reply and an incomplete replay', () => {
  expect(decodeFrame(j({ type: 'hello', serverStartedAt: 't', bootId: 'b1', features: ['seq'] }))).toEqual({
    type: 'hello',
    serverStartedAt: 't',
    bootId: 'b1',
    features: ['seq'],
  })
  expect(decodeFrame(j({ type: 'entry', sessionId: 's1', seq: 12, entry: { ...entry, id: '4' } }))).toMatchObject({
    type: 'entry',
    seq: 12,
  })
  expect(decodeFrame(j({ type: 'sync', sessionId: 's1', bootId: 'b1', seq: 415, resync: true }))).toEqual({
    type: 'sync',
    sessionId: 's1',
    bootId: 'b1',
    seq: 415,
    resync: true,
  })
  expect(decodeFrame(j({ type: 'replay-end', sessionId: 's1', lastReplayedEntryId: '9', resync: true }))).toEqual({
    type: 'replay-end',
    sessionId: 's1',
    lastReplayedEntryId: '9',
    resync: true,
  })
  // An older server's replay-end has no resync.
  expect(decodeFrame(j({ type: 'replay-end', sessionId: 's1', lastReplayedEntryId: null }))).toMatchObject({ resync: false })
  for (const bad of [
    { type: 'sync', sessionId: 's1', bootId: 'b1', seq: -1, resync: true },
    { type: 'sync', sessionId: 's1', bootId: 'b1', seq: 3 },
    { type: 'entry', sessionId: 's1', seq: '12', entry },
    { type: 'hello', serverStartedAt: 't', bootId: 7 },
  ]) {
    expect(decodeFrame(j(bad))).toBeNull()
  }
})

it('reads turn and needs-you activity, without any question text', () => {
  expect(decodeFrame('{"type":"activity","sessionId":"s1","activity":{"kind":"turn","turnId":"t_1","state":"ended","outcome":"stopped"}}'))
    .toMatchObject({ activity: { kind: 'turn', turnId: 't_1', state: 'ended', outcome: 'stopped' } })
  expect(decodeFrame('{"type":"activity","sessionId":"s1","activity":{"kind":"needs-you","questions":1,"approvals":0}}'))
    .toMatchObject({ activity: { kind: 'needs-you', questions: 1, approvals: 0 } })
  expect(decodeFrame('{"type":"activity","sessionId":"s1","activity":{"kind":"turn","turnId":"t_1","state":"odd","outcome":null}}')).toBeNull()
})

it('decodes what the server offers and the health summary', () => {
  expect(decodeFrame(j({ type: 'hello', serverStartedAt: 't', features: ['seq', 'fork'] }))).toEqual({
    type: 'hello', serverStartedAt: 't', bootId: null, features: ['seq', 'fork'],
  })
  expect(decodeFrame(j({ type: 'health', overall: 'unknown', attention: 0, reasons: ['channels_not_checked'] }))).toEqual({
    type: 'health', overall: 'unknown', attention: 0, reasons: ['channels_not_checked'],
  })
  const lists = { type: 'lists', tabs: [], recentSessions: [], archivedSessions: [], tabSessions: [], workingSessionIds: [] }
  expect(decodeFrame(j({ ...lists, failedSessionIds: ['s1'] }))).toMatchObject({ failedSessionIds: ['s1'] })
  expect(decodeFrame(j(lists))).toMatchObject({ failedSessionIds: [] })
  // A damaged summary is dropped rather than shown.
  expect(decodeFrame(j({ type: 'health', overall: 'fine', attention: 0, reasons: [] }))).toBeNull()
  expect(decodeFrame(j({ type: 'hello', serverStartedAt: 't', features: 'fork' }))).toBeNull()
})

it('keeps which sessions need a person in a lists frame', () => {
  const f = decodeFrame(JSON.stringify({ type: 'lists', tabs: [], recentSessions: [], archivedSessions: [], tabSessions: [], workingSessionIds: [], needsYouSessionIds: ['s1'] }))
  expect(f).toMatchObject({ type: 'lists', needsYouSessionIds: ['s1'] })
  const old = decodeFrame(JSON.stringify({ type: 'lists', tabs: [], recentSessions: [], archivedSessions: [], tabSessions: [] }))
  expect(old).toMatchObject({ type: 'lists', needsYouSessionIds: [] })
})

it('carries the status sections through a lists frame, and defaults them to none', () => {
  // A frame is rebuilt key by key, so a field left out of that list is dropped
  // silently — and the live lists replace the whole list state from this frame,
  // so a rail grouping from statusSections would go empty after the first one.
  const sections = [{ status: 'backlog', sessions: [{ id: 's1' }] }]
  const f = decodeFrame(JSON.stringify({ type: 'lists', tabs: [], recentSessions: [], archivedSessions: [], tabSessions: [], statusSections: sections }))
  expect(f).toMatchObject({ type: 'lists', statusSections: sections })
  const old = decodeFrame(JSON.stringify({ type: 'lists', tabs: [], recentSessions: [], archivedSessions: [], tabSessions: [] }))
  expect(old).toMatchObject({ type: 'lists', statusSections: [] })
})

it("reads an entry with only id, role and content as Seal's notice, not as damage", () => {
  const adoption = { id: 'adoption-builder', role: 'assistant', content: 'pinned host key for machine "builder".' }
  expect(decodeFrame(j({ type: 'entry', sessionId: 's1', entry: adoption }))).toEqual({ type: 'notice', sessionId: 's1', id: 'adoption-builder', text: 'pinned host key for machine "builder".' })
  expect(decodeFrame(j({ type: 'entry', sessionId: 's1', seq: 7, entry: adoption }))).toMatchObject({ type: 'notice', seq: 7 })
  for (const damaged of [{ ...adoption, content: 3 }, { ...adoption, role: 'user' }, { ...adoption, id: '' }, { ...adoption, direction: 'response' }]) {
    expect(decodeFrame(j({ type: 'entry', sessionId: 's1', entry: damaged }))).toBeNull()
  }
})
