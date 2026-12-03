import type { WireEntry } from '../wire/entry'
import { followOrphan, orphanedQuestion } from './orphan'

let n = 0
const entry = (direction: 'request' | 'response', payload: Record<string, unknown>): WireEntry => ({
  id: `e${++n}`, timestamp: '2026-01-01T10:00:00Z', direction, payload, harness: null, model: null, convLen: n,
  channel: null, userId: null, internal: null, raw: '',
})
const ask = (id: string, input: unknown) => entry('response', { content: [{ type: 'text', text: 'One question.' }, { type: 'tool_use', id, name: 'ASK_HUMAN', input }] })
const asked = (text: string) => entry('request', { messages: [{ role: 'user', content: [{ type: 'text', text }] }] })
const answered = (id: string) => entry('request', { messages: [{ role: 'user', content: [{ type: 'tool_result', tool_use_id: id, content: 'Blue' }] }] })
const failure = () => entry('request', { failure: { cause: 'interrupted' }, messages: [{ role: 'assistant', content: [{ type: 'text', text: 'A previous turn failed' }] }], op: null, result: null })
const step = (result: unknown) => entry('request', { op: { name: 'ASK_HUMAN' }, input: { question: 'Which colour?' }, messages: [], result })

it('a question whose turn ended without an answer is still open to a plain message', () => {
  const entries = [asked('pick a colour'), ask('tu1', { question: 'Which colour?', options: [{ label: 'Blue', description: 'calm' }, { label: 'Red' }] }), step(null), failure()]
  expect(orphanedQuestion(entries)).toEqual({
    id: 'orphan:tu1',
    question: 'Which colour?',
    options: [{ label: 'Blue', description: 'calm' }, { label: 'Red' }],
  })
})

it('an answered question, or one the conversation went past, is not open', () => {
  expect(orphanedQuestion([asked('x'), ask('tu1', { question: 'Which colour?' }), answered('tu1')])).toBeNull()
  expect(orphanedQuestion([asked('x'), ask('tu1', { question: 'Which colour?' }), step('Blue')])).toBeNull()
  expect(orphanedQuestion([ask('tu1', { question: 'Which colour?' }), failure(), asked('never mind')])).toBeNull()
  expect(orphanedQuestion([asked('x')])).toBeNull()
  expect(orphanedQuestion([])).toBeNull()
})

it('only questions with text count, and options without a label are left out', () => {
  expect(orphanedQuestion([ask('tu1', { question: '  ' })])).toBeNull()
  expect(orphanedQuestion([ask('tu1', { question: 'Q?', options: [{ label: '' }, { description: 'x' }, 'bad'] })])?.options).toEqual([])
})

it('tells only when the question changes', () => {
  let entries: WireEntry[] = [asked('x')]
  const listeners = new Set<() => void>()
  const transcript = { get: () => entries, subscribe: (fn: () => void) => (listeners.add(fn), () => listeners.delete(fn)), entries: () => entries }
  const store = followOrphan(transcript)
  let told = 0
  store.subscribe(() => told++)
  expect(store.get()).toBeNull()
  entries = [...entries, ask('tu9', { question: 'Q?' })]
  listeners.forEach((fn) => fn())
  expect(store.get()?.id).toBe('orphan:tu9')
  const same = store.get()
  entries = [...entries, failure()]
  listeners.forEach((fn) => fn())
  expect(store.get()).toBe(same)
  expect(told).toBe(1)
})
