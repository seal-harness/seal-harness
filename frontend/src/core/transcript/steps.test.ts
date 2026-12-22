import type { WireEntry } from '../wire/entry'
import { messageRows, type StepsRow, type TranscriptRow } from './messages'
import { resetRenderersForTests } from './rows'
import { durationText, ranText, stepsText } from './steps'
import { callLabel, inputLine, resultLine } from './tools'

const base = { harness: null, model: null, convLen: null, channel: null, userId: null, internal: null, raw: '' }

const said = (id: string, text: string): WireEntry => ({ ...base, id, timestamp: '2026-12-01T06:57:42.786Z', direction: 'request', payload: { messages: [{ role: 'user', content: [{ type: 'text', text }] }] } })
const response = (id: string, at: string, content: unknown[]): WireEntry => ({ ...base, id, timestamp: at, direction: 'response', model: 'llama3.2', payload: { content } })
const results = (id: string, at: string, blocks: unknown[]): WireEntry => ({ ...base, id, timestamp: at, direction: 'request', payload: { messages: [{ role: 'user', content: blocks }] } })
const use = (id: string, name: string, input: unknown = {}) => ({ type: 'tool_use', id, name, input })
const result = (useId: string, text: string, isError = false) => ({ type: 'tool_result', tool_use_id: useId, is_error: isError, content: [{ type: 'text', text }] })

// As a real turn records it: two tools asked for at once, their results, then the reply.
const used = response('1', '2026-12-01T06:57:42.792Z', [use('call_0', 'HARNESS_LIST'), use('call_1', 'NO_SUCH_TOOL', { path: 'nothing' })])
const back = results('2', '2026-12-01T06:57:44.795Z', [result('call_0', '[]'), result('call_1', 'OpNotFound (OpName "NO_SUCH_TOOL")', true)])
const reply = response('3', '2026-12-01T06:57:44.907Z', [{ type: 'text', text: '**Tools used for:** look around' }])
const turn = [said('0', 'tool: look around'), used, back, reply]

beforeEach(() => resetRenderersForTests())

const shape = (rows: readonly TranscriptRow[]) => rows.map((r) => (r.kind === 'message' ? `${r.from}: ${r.text}` : r.kind))
const stepsIn = (rows: readonly TranscriptRow[]) => rows.filter((r): r is StepsRow => r.kind === 'steps')

it('tool uses between two messages are one steps row, with each step, its result, and the failed one marked', () => {
  const rows = messageRows('s1', turn)
  expect(shape(rows)).toEqual(['you: tool: look around', 'steps', 'agent: **Tools used for:** look around'])
  expect(rows[1]).toEqual({
    kind: 'steps', key: 'steps-1-call_0', sessionId: 's1', entry: '2', at: '2026-12-01T06:57:42.792Z', streaming: false, failed: 1, ms: 2003, machine: null,
    ran: 'HARNESS_LIST · NO_SUCH_TOOL',
    steps: [
      { key: '1-call_0', name: 'HARNESS_LIST', label: 'HARNESS_LIST', input: '', full: '', anchor: 'tc-call_0', entry: '1', result: '[]', parts: [{ text: '[]', more: null }], done: true, failed: false },
      {
        key: '1-call_1', name: 'NO_SUCH_TOOL', label: 'NO_SUCH_TOOL', input: 'nothing', full: '{\n  "path": "nothing"\n}', anchor: 'tc-call_1', entry: '1', result: 'OpNotFound (OpName "NO_SUCH_TOOL")',
        parts: [{ text: 'OpNotFound (OpName "NO_SUCH_TOOL")', more: null }], done: true, failed: true,
      },
    ],
  })
})

it('steps appear as they happen: first without results, then with them, under the same key', () => {
  const early = stepsIn(messageRows('s1', [said('0', 'tool: look around'), used]))
  expect(early).toHaveLength(1)
  expect(early[0]).toMatchObject({ key: 'steps-1-call_0', failed: 0, ms: null })
  expect(early[0]!.steps.map((s) => [s.done, s.result])).toEqual([[false, null], [false, null]])
  const later = stepsIn(messageRows('s1', [said('0', 'tool: look around'), used, back]))
  expect(later[0]).toMatchObject({ key: 'steps-1-call_0', failed: 1 })
})

it('tool uses across several responses without text between them stay one row; text between starts a new one', () => {
  const second = response('3', '2026-12-01T06:57:45Z', [use('call_0', 'FILE_READ', { path: 'src/Main.hs' })])
  const secondBack = results('4', '2026-12-01T06:57:46Z', [result('call_0', 'module Main where\nmain = pure ()')])
  const talk = response('5', '2026-12-01T06:57:47Z', [{ type: 'text', text: 'Now the tests.' }, use('call_0', 'SHELL_EXEC', { command: 'make test' })])
  const talkBack = results('6', '2026-12-01T06:57:58Z', [result('call_0', 'ok\n[exit code: 2]')])
  const rows = messageRows('s1', [said('0', 'go'), used, back, second, secondBack, talk, talkBack])
  expect(shape(rows)).toEqual(['you: go', 'steps', 'agent: Now the tests.', 'steps'])
  const [first, last] = stepsIn(rows)
  expect(first!.steps.map((s) => [s.name, s.input, s.result])).toEqual([
    ['HARNESS_LIST', '', '[]'], ['NO_SUCH_TOOL', 'nothing', 'OpNotFound (OpName "NO_SUCH_TOOL")'], ['FILE_READ', 'src/Main.hs', 'module Main where …'],
  ])
  expect(first!.entry).toBe('4')
  // A non-zero exit code is information for the model, not a failed call: the
  // tool ran, and what the command exited with is the model's to read.
  expect(last).toMatchObject({ key: 'steps-5-call_0', failed: 0, steps: [{ name: 'SHELL_EXEC', input: 'make test', failed: false }] })
})

it('rows stay the same objects while nothing they show changes; a result changes only its own steps row', () => {
  const go = said('0', 'go')
  const before = messageRows('s1', [go, used])
  const after = messageRows('s1', [go, used, back])
  expect(after[0]).toBe(before[0])
  expect(after[1]).not.toBe(before[1])
  const again = messageRows('s1', [go, used, back, reply])
  expect(again[1]).toBe(after[1])
  expect((again[1] as StepsRow).steps[0]).toBe((after[1] as StepsRow).steps[0])
})

it('a tool that handles secrets shows neither its input nor its result', () => {
  const secret = response('1', '2026-12-01T06:57:42Z', [use('call_0', 'SECRET_MANAGE', { action: 'get', name: 'GITHUB_TOKEN' })])
  const secretBack = results('2', '2026-12-01T06:57:43Z', [result('call_0', 'ghp_secret')])
  const [row] = stepsIn(messageRows('s1', [secret, secretBack]))
  expect(row!.steps[0]).toMatchObject({ name: 'SECRET_MANAGE', input: '', result: null, parts: null, done: true })
})

it('a result the server shortened keeps where the rest of it is', () => {
  const ref = { entryId: '2', block: 0, part: 0 }
  const short = { type: 'tool_result', tool_use_id: 'call_0', is_error: false, content: [{ type: 'text', text: 'line one\nline', truncated: true, totalBytes: 50_000_000, ref }] }
  const [row] = stepsIn(messageRows('s1', [used, results('2', '2026-12-01T06:57:44Z', [short])]))
  expect(row!.steps[0]).toMatchObject({ result: 'line one …', parts: [{ text: 'line one\nline', more: { ref, totalBytes: 50_000_000 } }] })
})

it('input and result lines are one short line of plain text', () => {
  expect(inputLine('SHELL_EXEC', { command: 'echo  a\n  b' })).toBe('echo a b')
  expect(inputLine('SHELL_EXEC', { command: 'x'.repeat(300) })).toHaveLength(120)
  expect(inputLine('FILE_WRITE', { content: 'the whole file' })).toBe('')
  expect(inputLine('SHELL_EXEC', 'not an object')).toBe('')
  expect(resultLine('SHELL_EXEC', '\n\n<b>first</b>\nsecond')).toBe('<b>first</b> …')
  expect(resultLine('SHELL_EXEC', '')).toBe('')
  expect(resultLine('SHELL_EXEC', 'y'.repeat(300))).toMatch(/^y{119}…$/)
})

it('counts and durations read like the design', () => {
  expect([stepsText(1), stepsText(23)]).toEqual(['1 step', '23 steps'])
  expect([durationText(40), durationText(1200), durationText(42_000), durationText(372_000), durationText(3_900_000)]).toEqual(['under 1 s', '1.2 s', '42 s', '6 min 12 s', '1 h 5 min'])
})

it('a call is labelled by the binary BIN_EXEC ran, or else by its own name', () => {
  expect(callLabel('BIN_EXEC', { binary: 'git', args: ['status'] })).toBe('git')
  expect(callLabel('BIN_EXEC', { binary: '/nix/store/x/bin/gh', args: ['pr', 'view'] })).toBe('gh')
  expect(callLabel('BIN_EXEC', { binary: 'x'.repeat(60) })).toBe(`${'x'.repeat(31)}…`)
  expect(callLabel('BIN_EXEC', { binary: '   ' })).toBe('BIN_EXEC')
  expect(callLabel('BIN_EXEC', { args: [] })).toBe('BIN_EXEC')
  expect(callLabel('BIN_EXEC', 'not an object')).toBe('BIN_EXEC')
  expect(callLabel('SHELL_EXEC', { command: 'make test' })).toBe('SHELL_EXEC')
})

it('a closed row sums up what ran: labels in order, each repeated one counted, the tail counted', () => {
  expect(ranText([])).toBe('')
  expect(ranText(['FILE_READ'])).toBe('FILE_READ')
  expect(ranText(['git', 'rg', 'git'])).toBe('git ×2 · rg')
  expect(ranText(['a', 'b', 'c', 'd', 'e'])).toBe('a · b · c · d · and 1 more')
  // The first four labels cover five calls; the other two are counted.
  expect(ranText(['a', 'a', 'b', 'c', 'd', 'e', 'f'])).toBe('a ×2 · b · c · d · and 2 more')
})
