import type { WireEntry } from '../wire/entry'
import { messageRows, tokensText } from './messages'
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

it('lists who wrote each message, when, and its text; setup rows and bare tool calls are left out', () => {
  const rows = messageRows('s1', [
    asked('0', 'hello there'),
    replied('1', [{ type: 'tool_use', id: 't1', name: 'SHELL_EXEC', input: {} }]),
    replied('2', [{ type: 'text', text: '**Received:** hello' }], { input_tokens: 18000, output_tokens: 400 }),
  ])
  expect(rows).toEqual([
    { key: '0-user', entry: '0', from: 'you', sender: 'You', at: '2026-11-30T14:02:00Z', model: null, tokens: null, text: 'hello there', streaming: false },
    { key: '2', entry: '2', from: 'agent', sender: null, at: '2026-11-30T14:09:00Z', model: 'llama3.2', tokens: 18400, text: '**Received:** hello', streaming: false },
  ])
})

it('a reply without usage claims no token count', () => {
  const [row] = messageRows('s1', [replied('1', [{ type: 'text', text: 'ok' }])])
  expect(row?.tokens).toBeNull()
})

it('rows of unchanged entries stay the same objects when an entry is added', () => {
  const first = [asked('0', 'hi'), replied('1', [{ type: 'text', text: 'ok' }])]
  const before = messageRows('s1', first)
  const after = messageRows('s1', [...first, asked('2', 'again')])
  expect(after[0]).toBe(before[0])
  expect(after[1]).toBe(before[1])
  expect(after).toHaveLength(3)
})

it('token counts read like the design', () => {
  expect([tokensText(30), tokensText(999), tokensText(18_400), tokensText(120_000)]).toEqual([
    '30 tokens', '999 tokens', '18.4k tokens', '120k tokens',
  ])
})
