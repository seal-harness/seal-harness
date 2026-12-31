import type { WireEntry } from '../wire/entry'
import { callsOf } from './tools'

const base = { harness: null, model: null, convLen: null, channel: null, userId: null, internal: null, raw: '' }

const response = (content: unknown[], machines?: unknown): WireEntry => ({
  ...base,
  id: '1',
  timestamp: '2026-12-01T06:57:42Z',
  direction: 'response',
  payload: { content },
  ...(machines === undefined ? {} : { machines }),
} as WireEntry)

it('a call carries no machine of its own: the wire map supplies it, not the input', () => {
  const [call] = callsOf(response([{ type: 'tool_use', id: 't1', name: 'SHELL', input: { command: 'make', machine: 'mac-mini' } }]))
  // The input may NAME a machine, but that is the request, not the answer:
  // callsOf must not read it. The machine comes from the machines map.
  expect(call?.machine).toBeUndefined()
})
