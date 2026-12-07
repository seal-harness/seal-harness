import type { WireEntry } from '../wire/entry'
import { messageRows } from './messages'
import { resetRenderersForTests } from './rows'

const base = { harness: null, model: null, convLen: null, channel: null, userId: null, internal: null, raw: '' }

const request = (id: string, at: string, payload: Record<string, unknown>): WireEntry => ({ ...base, id, timestamp: at, direction: 'request', payload })
const response = (id: string, at: string, content: unknown[]): WireEntry => ({ ...base, id, timestamp: at, direction: 'response', model: 'llama3.2', payload: { content } })
const said = (id: string, text: string) => request(id, '2026-12-01T06:57:38.112Z', { messages: [{ role: 'user', content: [{ type: 'text', text }] }] })
const results = (id: string, at: string, blocks: unknown[]) => request(id, at, { messages: [{ role: 'user', content: blocks }] })
const result = (useId: string, text: string, isError = false) => ({ type: 'tool_result', tool_use_id: useId, is_error: isError, content: [{ type: 'text', text }] })

// As a real turn records them: the question asked, the harness entry of the
// ask, the answer as the tool's result, then the reply.
const askInput = { question: 'Which colour?', options: [{ label: 'Blue', description: 'Answer "Blue"' }, { label: 'Green', description: 'Answer "Green"' }] }
const asking = [
  said('0', 'ask: Which colour? | Blue | Green'),
  response('1', '2026-12-01T06:57:38.120Z', [{ type: 'tool_use', id: 'call_0', name: 'ASK_HUMAN', input: askInput }]),
  request('2', '2026-12-01T06:57:38.122Z', { channel: null, input: askInput, messages: [], op: { name: 'ASK_HUMAN' }, result: null }),
]
const answered = [
  ...asking,
  results('3', '2026-12-01T06:59:10.222Z', [result('call_0', 'Green')]),
  response('4', '2026-12-01T06:59:10.275Z', [{ type: 'text', text: '**Answer received:** Green' }]),
]

beforeEach(() => resetRenderersForTests())

const shape = (rows: ReturnType<typeof messageRows>) => rows.map((r) => (r.kind === 'message' ? `${r.from}: ${r.text}` : r.kind))

it('an open question has no row; the transcript shows it once answered', () => {
  expect(shape(messageRows('s1', asking))).toEqual(['you: ask: Which colour? | Blue | Green'])
  expect(shape(messageRows('s1', answered))).toEqual(['you: ask: Which colour? | Blue | Green', 'decision', 'agent: **Answer received:** Green'])
})

it('an answered question shows what was asked, the answer chosen and when it was answered', () => {
  const row = messageRows('s1', answered)[1]
  expect(row).toEqual({
    kind: 'decision', key: '1-ask-call_0', entry: '3', at: '2026-12-01T06:59:10.222Z', streaming: false,
    outcome: 'Answered', ok: true, question: 'Which colour?', preview: 'Which colour?',
    answer: 'Green', tool: null, input: '',
  })
})

it("an answered question's preview is its words without the markup", () => {
  const markup = { question: '**Heads up**:\n\n- the build is red\n- `make check` failed', options: [{ label: 'Yes', description: '' }] }
  const rows = messageRows('s1', [
    said('0', 'ask: heads up'),
    response('1', '2026-12-01T06:57:38.120Z', [{ type: 'tool_use', id: 'call_0', name: 'ASK_HUMAN', input: markup }]),
    results('3', '2026-12-01T06:59:10.222Z', [result('call_0', 'Yes')]),
  ])
  expect(rows[1]).toMatchObject({ question: markup.question, preview: 'Heads up: the build is red make check failed' })
})

it('a question with no text has no preview', () => {
  const rows = messageRows('s1', [
    said('0', 'ask'),
    response('1', '2026-12-01T06:57:38.120Z', [{ type: 'tool_use', id: 'call_0', name: 'ASK_HUMAN', input: { question: '   ' } }]),
    results('3', '2026-12-01T06:59:10.222Z', [result('call_0', 'Yes')]),
  ])
  expect(rows[1]).toMatchObject({ question: null, preview: null })
})

it('an approval has no preview: its line is the tool input', () => {
  const [row] = messageRows('s1', [approval('9', 'once')])
  expect(row).toMatchObject({ preview: null })
})

it('a question that ended without an answer says so and shows no answer', () => {
  const rows = messageRows('s1', [...asking, results('3', '2026-12-01T07:00:00Z', [result('call_0', 'cancelled', true)])])
  expect(rows[1]).toMatchObject({ kind: 'decision', outcome: 'Not answered', ok: false, question: 'Which colour?', answer: null })
})

it.each([
  '(cancelled — no answer given)',
  '(timed out — no answer given)',
  '(no answer given)',
])('a question closed with "%s" (Stop, timeout) is not answered', (text) => {
  const rows = messageRows('s1', [...asking, results('3', '2026-12-01T07:00:00Z', [result('call_0', text)])])
  expect(rows[1]).toMatchObject({ kind: 'decision', outcome: 'Not answered', ok: false, question: 'Which colour?', answer: null })
})

it('an answer that only mentions those words is still an answer', () => {
  const rows = messageRows('s1', [...asking, results('3', '2026-12-01T07:00:00Z', [result('call_0', 'no answer given yet, ask later')])])
  expect(rows[1]).toMatchObject({ outcome: 'Answered', answer: 'no answer given yet, ask later' })
})

it('a question is not a step', () => {
  expect(messageRows('s1', answered).some((r) => r.kind === 'steps')).toBe(false)
})

it('the same tool id in a later turn is a new question with its own answer', () => {
  const again = [
    ...answered,
    said('5', 'ask: Ship it? | Yes | No'),
    response('6', '2026-12-01T07:01:00Z', [{ type: 'tool_use', id: 'call_0', name: 'ASK_HUMAN', input: { question: 'Ship it?' } }]),
    results('7', '2026-12-01T07:02:00Z', [result('call_0', 'Yes')]),
  ]
  const decisions = messageRows('s1', again).filter((r) => r.kind === 'decision')
  expect(decisions.map((d) => [d.key, d.question, d.answer])).toEqual([['1-ask-call_0', 'Which colour?', 'Green'], ['6-ask-call_0', 'Ship it?', 'Yes']])
})

const approval = (id: string, scope: string, op = 'SHELL_EXEC', input: unknown = { command: 'git push origin fix/utf8-writer' }) =>
  request(id, '2026-12-01T14:21:00Z', { messages: [], harness: null, op: { name: op }, input, result: null, channel: null, approval: { scope } })

it('a decided approval is a decision row with the outcome, the tool, a line of its input and the time', () => {
  const [row] = messageRows('s1', [approval('9', 'once')])
  expect(row).toEqual({
    kind: 'decision', key: '9-approval', entry: '9', at: '2026-12-01T14:21:00Z', streaming: false,
    outcome: 'Allowed once', ok: true, question: null, preview: null, answer: null,
    tool: 'SHELL_EXEC', input: 'git push origin fix/utf8-writer',
  })
})

it('each approval scope reads as its outcome; a rejection is not ok', () => {
  const rows = messageRows('s1', [approval('1', 'for_session'), approval('2', 'always'), approval('3', 'rejected')])
  expect(rows.map((r) => (r.kind === 'decision' ? [r.outcome, r.ok] : null))).toEqual([
    ['Allowed for this session', true], ['Always allowed', true], ['Rejected', false],
  ])
})

it('an approval of a tool that handles secrets shows nothing of its input', () => {
  const [row] = messageRows('s1', [approval('1', 'once', 'SECRET_MANAGE', { action: 'set', name: 'GITHUB_TOKEN', value: 'ghp_x' })])
  expect(row).toMatchObject({ tool: 'SECRET_MANAGE', input: '' })
})

it('decision rows stay the same objects while nothing about them changes', () => {
  const decided = approval('5', 'once')
  const before = messageRows('s1', [...answered, decided])
  const after = messageRows('s1', [...answered, decided, said('6', 'thanks')])
  expect(after[1]).toBe(before[1])
  expect(after[3]).toBe(before[3])
})
