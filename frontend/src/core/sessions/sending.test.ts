import type { SessionStatus } from './status'
import { sendBlock, waitsForTurn } from './sending'

const idle: SessionStatus = { state: { s: 'idle' }, waiting: 0, since: null }
const working: SessionStatus = { state: { s: 'working', turnId: 't1' }, waiting: 0, since: null }

it('an idle or failed session takes a message while live updates arrive', () => {
  expect(sendBlock(idle, 0, true)).toBeNull()
  expect(sendBlock({ ...idle, state: { s: 'failed' } }, 0, true)).toBeNull()
})

it('a running or stopping turn does not block sending; the message waits for the turn', () => {
  const stopping: SessionStatus = { ...idle, state: { s: 'stopping', turnId: null } }
  expect(sendBlock(working, 0, true)).toBeNull()
  expect(sendBlock(stopping, 0, true)).toBeNull()
  expect(waitsForTurn(working)).toBe(true)
  expect(waitsForTurn(stopping)).toBe(true)
  expect(waitsForTurn(idle)).toBe(false)
  expect(waitsForTurn({ ...idle, state: { s: 'failed' } })).toBe(false)
})

it('an open question wins over the running turn it belongs to', () => {
  expect(sendBlock({ ...working, waiting: 1 }, 0, true)).toBe('question')
  expect(sendBlock(working, 1, true)).toBe('question')
  expect(sendBlock(idle, 1, true)).toBe('question')
})

it('without live updates nothing is sent, whatever the session does', () => {
  expect(sendBlock(idle, 0, false)).toBe('offline')
  expect(sendBlock({ ...working, waiting: 1 }, 1, false)).toBe('offline')
})
