import type { WireEntry } from '../wire/entry'
import { messageRows, messageTime, tokensSplitText, tokensText } from './messages'
import { resetRenderersForTests } from './rows'

const base = { harness: null, model: null, convLen: null, channel: null, userId: null, internal: null, raw: '' }

const asked = (id: string, text: string): WireEntry => ({
  ...base,
  id,
  timestamp: '2026-11-30T14:02:00Z',
  direction: 'request',
  channel: 'web',
  model: 'llama3.2',
  payload: { system: 'be brief', tools: [{ name: 'SHOW_HUMAN' }], messages: [{ role: 'user', content: [{ type: 'text', text }] }] },
})

const replied = (id: string, content: unknown[], usage?: unknown): WireEntry => ({
  ...base,
  id,
  timestamp: '2026-11-30T14:09:00Z',
  direction: 'response',
  model: 'llama3.2',
  payload: usage === undefined ? { content } : { content, usage },
})

beforeEach(() => resetRenderersForTests())

/** The rows after the system prompt and tools rows. */
const talk = (rows: ReturnType<typeof messageRows>) => rows.filter((r) => r.kind !== 'preamble')

it('lists who wrote each message, when, and its text, after the system prompt and the tools sent', () => {
  const rows = messageRows('s1', [
    asked('0', 'hello there'),
    replied('2', [{ type: 'text', text: '**Received:** hello' }], { input_tokens: 18000, output_tokens: 400 }),
  ])
  expect(rows).toEqual([
    { kind: 'preamble', key: '0-sys', entry: '0', at: '2026-11-30T14:02:00Z', streaming: false, title: 'System prompt', summary: 'be brief', body: 'be brief', mono: false, what: 'system' },
    { kind: 'preamble', key: '0-tools', entry: '0', at: '2026-11-30T14:02:00Z', streaming: false, title: 'Tools', summary: '1 tool: SHOW_HUMAN', body: '[\n  {\n    "name": "SHOW_HUMAN"\n  }\n]', mono: true, what: 'tools' },
    // `genericSender`: this message came with no channel identity, so "You" is our word for the reader.
    { kind: 'message', key: '0-user', entry: '0', from: 'you', sender: 'You', genericSender: true, at: '2026-11-30T14:02:00Z', model: null, tokens: null, text: 'hello there', streaming: false },
    { kind: 'message', key: '2', entry: '2', from: 'agent', sender: null, at: '2026-11-30T14:09:00Z', model: 'llama3.2', tokens: 18400, split: { in: 18000, out: 400 }, text: '**Received:** hello', streaming: false },
  ])
})

// The row carries the fact, set where the channel is known. A person on a chat channel may be
// called "You", and their message must not then be mistaken for the reader's own.
it('marks the generic "You" as generic, and a channel message\'s sender as a name', () => {
  // The first row is the system prompt the entry carries; the user message is the one after it.
  const rowFor = (channel: string | null) =>
    (messageRows('s1', [{ ...asked('0', 'hello there'), channel }]) as { from?: string; genericSender?: boolean }[])
      .find((r) => r.from === 'you')!
  // A message with no channel identity: "You" is our own word for the reader.
  expect(rowFor(null).genericSender).toBe(true)
  expect(rowFor('web').genericSender).toBe(true)
  // A message that arrived over a channel: its sender is a person, whatever they are called.
  expect(rowFor('telegram').genericSender).toBeUndefined()
  expect(rowFor('signal').genericSender).toBeUndefined()
})

it('renders a durable session notice as a Seal note row', () => {
  const notice: WireEntry = {
    ...base,
    id: 'n1',
    timestamp: '2026-12-23T10:00:00Z',
    direction: 'request',
    payload: { sessionNotice: 'Request not sent: dropping older messages was not approved.', messages: [] },
  }
  expect(messageRows('s1', [notice])).toEqual([
    {
      kind: 'message', key: 'n1-session-notice', entry: 'n1', from: 'seal', sender: 'Seal',
      at: '2026-12-23T10:00:00Z', model: null, tokens: null,
      text: 'Request not sent: dropping older messages was not approved.', note: true, streaming: false,
    },
  ])
})

it('a reply that was stopped keeps its text and says so', () => {
  const [, partial] = talk(messageRows('s1', [asked('0', 'go'), { ...replied('1', [{ type: 'text', text: 'Half a rep' }]), outcome: 'stopped' }]))
  expect(partial).toMatchObject({ kind: 'message', from: 'agent', text: 'Half a rep', stopped: true })
  const [, whole] = talk(messageRows('s3', [asked('0', 'go'), { ...replied('1', [{ type: 'text', text: 'Done' }]), outcome: 'completed' }]))
  expect(whole && 'stopped' in whole).toBe(false)
})

it('a reply without usage claims no token count', () => {
  const [row] = messageRows('s1', [replied('1', [{ type: 'text', text: 'ok' }])])
  expect(row).toMatchObject({ kind: 'message', tokens: null })
})

it('rows of unchanged entries stay the same objects when an entry is added', () => {
  const first = [asked('0', 'hi'), replied('1', [{ type: 'text', text: 'ok' }])]
  const before = talk(messageRows('s1', first))
  const after = talk(messageRows('s1', [...first, asked('2', 'again')]))
  expect(after[0]).toBe(before[0])
  expect(after[1]).toBe(before[1])
  expect(after).toHaveLength(3)
})

it('token counts read like the design', () => {
  expect([tokensText(30), tokensText(999), tokensText(18_400), tokensText(120_000), tokensText(132_005_500)]).toEqual([
    '30 tokens', '999 tokens', '18.4k tokens', '120k tokens', '132M tokens',
  ])
})

const withFiles = (id: string, content: unknown[]): WireEntry => ({
  ...asked(id, ''),
  payload: { messages: [{ role: 'user', content }] },
})

it('a message with files lists each one, with where to show and save it, even without text', () => {
  const [row] = messageRows('s 1', [withFiles('0', [
    { type: 'image', attachmentId: 'att_a', name: 'shot.png', mediaType: 'image/png', path: 'uploads/x.png', size: 68 },
    { type: 'file', attachmentId: 'att_b', name: 'notes.txt', mediaType: 'text/plain', path: 'uploads/y.txt', size: 12 },
    { type: 'image', name: 'no id' },
  ])])
  expect(row).toMatchObject({ from: 'you', text: '' })
  expect(row?.kind === 'message' && row.attachments).toEqual([
    { key: 'att-0-0', kind: 'image', name: 'shot.png', mediaType: 'image/png', size: 68, view: '/api/sessions/s%201/attachments/att_a', download: '/api/sessions/s%201/attachments/att_a?download=1' },
    { key: 'att-0-1', kind: 'file', name: 'notes.txt', mediaType: 'text/plain', size: 12, view: '/api/sessions/s%201/attachments/att_b', download: '/api/sessions/s%201/attachments/att_b?download=1' },
  ])
})

it('a turn that failed on an image says so in a fixed sentence', () => {
  const failed: WireEntry = { ...base, id: '5', timestamp: '', direction: 'request', payload: { failure: { headline: 'the model does not accept images', cause: 'images-not-supported', ref: 'r1' } } }
  const [row] = messageRows('s1', [failed])
  expect(row).toMatchObject({ from: 'seal', text: '⚠ Turn failed. This model does not accept images.', failed: true })
})

it('every message is a point to fork from, a reply that uses tools too; an entry from an old file is not', () => {
  const rows = messageRows('s1', [
    { ...asked('0', 'go'), convLen: 1 },
    { ...replied('1', [{ type: 'text', text: 'Looking' }, { type: 'tool_use', id: 't1', name: 'READ_FILE', input: {} }]), convLen: 2 },
    { ...replied('2', [{ type: 'text', text: 'Done' }]), convLen: 4 },
    replied('3', [{ type: 'text', text: 'From an old file' }]),
  ])
  const messages = rows.filter((r) => r.kind === 'message')
  expect(messages.map((r) => r.forkAt)).toEqual([1, 2, 4, undefined])
})

it('each step is a point to fork from: after its result, or after the reply that asked for it while no result is back', () => {
  const results = (id: string, convLen: number, ...ids: string[]): WireEntry => ({
    ...base, id, timestamp: '2026-11-30T14:03:00Z', direction: 'request', convLen,
    payload: { messages: [{ role: 'user', content: ids.map((t) => ({ type: 'tool_result', tool_use_id: t, content: 'ok' })) }] },
  })
  const rows = messageRows('s1', [
    { ...asked('0', 'go'), convLen: 1 },
    { ...replied('1', [{ type: 'tool_use', id: 't1', name: 'READ_FILE', input: {} }, { type: 'tool_use', id: 't2', name: 'READ_FILE', input: {} }]), convLen: 2 },
    results('2', 3, 't1', 't2'),
    { ...replied('3', [{ type: 'tool_use', id: 't3', name: 'SHELL', input: {} }]), convLen: 4 },
  ])
  const steps = rows.flatMap((r) => (r.kind === 'steps' ? r.steps : []))
  expect(steps.map((s) => [s.name, s.forkAt])).toEqual([['READ_FILE', 3], ['READ_FILE', 3], ['SHELL', 4]])
})

it('a failed turn and a message shown to the person are points to fork from', () => {
  const failed: WireEntry = { ...base, id: '5', timestamp: '', direction: 'request', convLen: 3, payload: { failure: { headline: 'boom', cause: 'provider', ref: 'r1' } } }
  const shown: WireEntry = { ...replied('6', [{ type: 'tool_use', id: 's1', name: 'SHOW_HUMAN', input: { message: 'Look' } }]), convLen: 4 }
  const rows = talk(messageRows('s1', [failed, shown]))
  expect(rows.map((r) => r.kind === 'message' && [r.text, r.forkAt])).toEqual([['⚠ Turn failed — boom', 3], ['Look', 4]])
})

it('a repository set up for the session is its own row, saying what was cloned and from where', () => {
  const op = (id: string, status: string): WireEntry => ({
    ...base, id, timestamp: '2026-11-30T14:01:00Z', direction: 'request',
    payload: { messages: [], op: { name: 'SETUP_REPO' }, input: { url: 'git://h/r', branch: 'dev' }, result: { status, target: 'r' } },
  })
  const rows = talk(messageRows('s1', [op('a', 'cloned'), op('b', 'failed'), asked('c', 'hello')]))
  expect(rows.map((r) => (r.kind === 'message' ? [r.from, r.text] : r.kind))).toEqual([
    ['seal', 'Cloned into r (branch dev) from `git://h/r`'],
    ['seal', 'Clone failed from `git://h/r`'],
    ['you', 'hello'],
  ])
})

it('a message shown to the person is its own message row, in place among the steps', () => {
  const rows = messageRows('s1', [
    asked('0', 'go'),
    replied('1', [
      { type: 'text', text: 'Looking' },
      { type: 'tool_use', id: 't1', name: 'READ_FILE', input: { path: 'a' } },
      { type: 'tool_use', id: 't2', name: 'SHOW_HUMAN', input: { message: '**Look** at this' } },
      { type: 'tool_use', id: 't3', name: 'READ_FILE', input: { path: 'b' } },
    ]),
  ])
  const shown = rows.filter((r) => r.kind !== 'preamble').map((r) => (r.kind === 'message' ? `${r.from}:${r.text}` : r.kind === 'steps' ? r.steps.map((s) => s.name).join('+') : r.kind))
  expect(shown).toEqual(['you:go', 'agent:Looking', 'READ_FILE', 'agent:**Look** at this', 'READ_FILE'])
})

it('thinking is kept with the reply, and a reply that only thought still has a row', () => {
  const rows = messageRows('s1', [
    replied('1', [{ type: 'thinking', thinking: 'Hmm.' }, { type: 'text', text: 'Yes' }]),
    replied('2', [{ type: 'thinking', thinking: 'Only this.' }]),
  ])
  expect(rows.map((r) => r.kind === 'message' && [r.text, r.thinking])).toEqual([['Yes', ['Hmm.']], ['', ['Only this.']]])
})

it('an empty reply from the model leaves a row saying so', () => {
  const rows = messageRows('s1', [
    { ...replied('1', []), payload: { content: [], stop: 'end_turn' } },
    { ...replied('2', []), payload: { content: [], stop: 'max_tokens' } },
  ])
  expect(rows.map((r) => r.kind === 'message' && r.text)).toEqual(['(empty response)', '(truncated — continuing…)'])
})

it('a response entry with no content and no stop reason is not a reply and leaves no row', () => {
  const rows = talk(messageRows('s1', [asked('0', 'hi'), { ...replied('1', []), payload: { content: [], stop: null } }]))
  expect(rows.map((r) => r.kind === 'message' && r.text)).toEqual(['hi'])
})

it('a model change is a small note from Seal, with no fork', () => {
  const change: WireEntry = {
    ...base, id: 'm1', timestamp: '2026-11-30T14:05:00Z', direction: 'request',
    payload: { messages: [], harness: 'model-change', modelChange: { provider: 'ollama', model: 'fake:latest' } },
  }
  const rows = talk(messageRows('s1', [asked('0', 'hi'), change]))
  expect(rows[1]).toEqual({
    kind: 'message', key: 'm1-model', entry: 'm1', from: 'seal', sender: 'Seal', at: '2026-11-30T14:05:00Z',
    model: null, tokens: null, text: 'Model changed to fake:latest (ollama)', note: true, streaming: false,
  })
})

it('a stop with nothing running is a small note from Seal saying what it stopped', () => {
  const stop = (id: string, cancelledRuns: number): WireEntry => ({
    ...base, id, timestamp: '2026-11-30T14:06:00Z', direction: 'request',
    payload: { messages: [], harness: 'stop', stopNote: { cancelledRuns } },
  })
  const rows = talk(messageRows('s1', [asked('0', 'hi'), stop('s1', 0), stop('s2', 1), stop('s3', 2)]))
  expect(rows.slice(1).map((r) => r.kind === 'message' && [r.text, r.note, r.forkAt])).toEqual([
    ['Stopped. Nothing was running.', true, undefined],
    ['Stopped 1 delegated run.', true, undefined],
    ['Stopped 2 delegated runs.', true, undefined],
  ])
})

it('a loaded skill is its own row, named, with the skill in a part that opens', () => {
  const load: WireEntry = {
    ...base, id: 'k1', timestamp: '2026-11-30T14:04:00Z', direction: 'request', channel: 'web',
    payload: {
      messages: [], op: { name: 'SKILL_MANAGE' }, input: { action: 'load', id: 'demo-skill' },
      result: { id: 'demo-skill', description: 'A demo', body: '# Demo\nDo the thing.' },
    },
  }
  const rows = messageRows('s1', [load, asked('2', 'Skill loaded.')])
  expect(rows[0]).toEqual({
    kind: 'preamble', key: 'k1-skillload', entry: 'k1', at: '2026-11-30T14:04:00Z', streaming: false,
    title: 'Skill demo-skill', summary: 'A demo', body: '# Demo\nDo the thing.', mono: false, what: 'skill',
  })
})

it('a step carries its whole input and the anchor a link to it uses; a secret tool shows none', () => {
  const rows = messageRows('s1', [
    replied('1', [
      { type: 'tool_use', id: 't1', name: 'WRITE_FILE', input: { path: 'a.txt', content: 'line one\nline two' } },
      { type: 'tool_use', id: 't2', name: 'SECRET_MANAGE', input: { action: 'get', name: 'k' } },
    ]),
  ])
  const steps = rows.find((r) => r.kind === 'steps')
  expect(steps?.kind === 'steps' && steps.steps.map((s) => [s.anchor, s.full])).toEqual([
    ['tc-t1', '{\n  "path": "a.txt",\n  "content": "line one\\nline two"\n}'],
    ['tc-t2', ''],
  ])
})

it('the system prompt and tools rows move to the start when earlier messages load', () => {
  const later = [asked('2', 'again'), replied('3', [{ type: 'text', text: 'ok' }])]
  expect(messageRows('s1', later).map((r) => r.key)).toEqual(['2-sys', '2-tools', '2-user', '3'])
  const whole = messageRows('s1', [asked('0', 'hi'), replied('1', [{ type: 'text', text: 'hello' }]), ...later])
  expect(whole.map((r) => r.key)).toEqual(['0-sys', '0-tools', '0-user', '1', '2-user', '3'])
})

it('says how a reply\'s tokens split into in and out', () => {
  expect(tokensSplitText(18_400, { in: 18_000, out: 400 })).toBe('18.4k tokens (18k in, 400 out)')
  expect(tokensSplitText(30)).toBe('30 tokens')
})

it('a message from today shows the time; one from an earlier day shows the date too', () => {
  const now = new Date(2026, 11, 1, 9, 30)
  expect(messageTime(new Date(2026, 11, 1, 8, 5).toISOString(), now)).toBe('08:05')
  expect(messageTime(new Date(2026, 10, 30, 21, 18).toISOString(), now)).toBe('2026-11-30 21:18')
  expect(messageTime('', now)).toBe('')
})

// ---------------------------------------------------------------------------
// Issue #477: each tool call carries the machine it ran on, and a run of
// calls is split into one block per machine so the name is stated once.
// ---------------------------------------------------------------------------

/** A response that asked for these tool calls. */
const callsOut = (id: string, ...ids: string[]): WireEntry => ({
  ...base,
  id,
  timestamp: '2026-11-30T14:02:00Z',
  direction: 'response',
  model: 'llama3.2',
  payload: { content: ids.map((t) => ({ type: 'tool_use', id: t, name: 'SHELL', input: { command: 'true' } })) },
})

/** The request that answers them, carrying the machine each ran on. */
const answers = (id: string, machines: Record<string, { name: string; ran: boolean }>, ...ids: string[]): WireEntry => ({
  ...base,
  id,
  timestamp: '2026-11-30T14:03:00Z',
  direction: 'request',
  convLen: 3,
  machines,
  payload: { messages: [{ role: 'user', content: ids.map((t) => ({ type: 'tool_result', tool_use_id: t, content: 'ok' })) }] },
})

const blocks = (rows: ReturnType<typeof messageRows>) => rows.filter((r) => r.kind === 'steps')

it('gives each tool block the machine its calls ran on', () => {
  const rows = messageRows('s1', [
    callsOut('1', 't1', 't2'),
    answers('2', { t1: { name: 'local', ran: true }, t2: { name: 'local', ran: true } }, 't1', 't2'),
  ])
  expect(blocks(rows).map((b) => b.machine)).toEqual([{ name: 'local', ran: true }])
})

it('splits a run of calls when the machine changes, in order (A A B A -> three blocks)', () => {
  const rows = messageRows('s1', [
    callsOut('1', 't1', 't2'),
    answers('2', { t1: { name: 'alpha', ran: true }, t2: { name: 'alpha', ran: true } }, 't1', 't2'),
    callsOut('3', 't3'),
    answers('4', { t3: { name: 'beta', ran: true } }, 't3'),
    callsOut('5', 't4'),
    answers('6', { t4: { name: 'alpha', ran: true } }, 't4'),
  ])
  expect(blocks(rows).map((b) => [b.machine?.name, b.steps.length])).toEqual([
    ['alpha', 2],
    ['beta', 1],
    ['alpha', 1],
  ])
})

it('gives a machine-less run no machine (null) and does not merge it with a machine run', () => {
  const bare = (id: string, ...ids: string[]): WireEntry => ({
    ...base, id, timestamp: '2026-11-30T14:03:00Z', direction: 'request', convLen: 3,
    payload: { messages: [{ role: 'user', content: ids.map((t) => ({ type: 'tool_result', tool_use_id: t, content: 'ok' })) }] },
  })
  const rows = messageRows('s1', [
    callsOut('1', 't1'),
    bare('2', 't1'),
    callsOut('3', 't2'),
    answers('4', { t2: { name: 'local', ran: true } }, 't2'),
  ])
  expect(blocks(rows).map((b) => b.machine)).toEqual([null, { name: 'local', ran: true }])
})

it('a call that could not run keeps the name it asked for, marked as not run there', () => {
  const rows = messageRows('s1', [
    callsOut('1', 't1'),
    answers('2', { t1: { name: 'forbidden', ran: false } }, 't1'),
  ])
  expect(blocks(rows).map((b) => b.machine)).toEqual([{ name: 'forbidden', ran: false }])
})

it('a failed alpha does not merge with one that really ran on alpha', () => {
  const rows = messageRows('s1', [
    callsOut('1', 't1'),
    answers('2', { t1: { name: 'alpha', ran: false } }, 't1'),
    callsOut('3', 't2'),
    answers('4', { t2: { name: 'alpha', ran: true } }, 't2'),
  ])
  expect(blocks(rows).map((b) => [b.machine?.name, b.machine?.ran])).toEqual([
    ['alpha', false],
    ['alpha', true],
  ])
})

it('the same call id in two turns takes its own turn machine', () => {
  const rows = messageRows('s1', [
    callsOut('1', 't1'),
    answers('2', { t1: { name: 'alpha', ran: true } }, 't1'),
    callsOut('3', 't1'),
    answers('4', { t1: { name: 'beta', ran: true } }, 't1'),
  ])
  expect(blocks(rows).map((b) => b.machine?.name)).toEqual(['alpha', 'beta'])
})

it('a single call on a machine still gets its own block with that machine', () => {
  const rows = messageRows('s1', [
    callsOut('1', 't1'),
    answers('2', { t1: { name: 'local', ran: true } }, 't1'),
  ])
  expect(blocks(rows).map((b) => b.machine?.name)).toEqual(['local'])
})

it('a transcript with no machine recorded renders as before (machine null)', () => {
  const rows = messageRows('s1', [
    callsOut('1', 't1', 't2'),
    { ...base, id: '2', timestamp: '2026-11-30T14:03:00Z', direction: 'request', convLen: 3,
      payload: { messages: [{ role: 'user', content: [{ type: 'tool_result', tool_use_id: 't1', content: 'ok' }, { type: 'tool_result', tool_use_id: 't2', content: 'ok' }] }] } },
  ])
  expect(blocks(rows).map((b) => [b.machine, b.steps.length])).toEqual([[null, 2]])
})

it('a machine that lands on the SAME request entry still shows (no stale cached row)', () => {
  // A live update adds the machines map to the entry the reader is already
  // looking at — the same object, so the per-entry pieces cache is a hit and
  // the steps are the SAME Step objects. Only the machine differs. Reusing
  // the cached row here would show the stale machine-less one.
  const response = callsOut('1', 't1')
  const request: WireEntry = {
    ...base, id: '2', timestamp: '2026-11-30T14:03:00Z', direction: 'request', convLen: 3,
    payload: { messages: [{ role: 'user', content: [{ type: 'tool_result', tool_use_id: 't1', content: 'ok' }] }] },
  }
  expect(blocks(messageRows('s1', [response, request])).map((b) => b.machine)).toEqual([null])
  request.machines = { t1: { name: 'local', ran: true } }
  expect(blocks(messageRows('s1', [response, request])).map((b) => b.machine))
    .toEqual([{ name: 'local', ran: true }])
})
