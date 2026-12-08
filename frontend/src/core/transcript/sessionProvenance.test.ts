import type { WireEntry } from '../wire/entry'
import { messageRows } from './messages'
import { resetRenderersForTests } from './rows'
import { groupTurns } from './turns'
import { renderRows } from './render'
import type { FoldBundle } from './overrides'
import { failedMessage } from '../drafts/sendAgain'

/**
 * A message another session sent with SESSION_SEND arrives as a user-role
 * message whose entry records channel "agent" and the sender as the user id.
 * It is not the operator's: the transcript must say who it is from, and must
 * not treat it as the reader's own.
 */

const base = { harness: null, model: null, convLen: null, channel: null, userId: null, internal: null, raw: '' }

const fromSession = (id: string, text: string, sender: string): WireEntry => ({
  ...base,
  id,
  timestamp: '2026-12-08T14:57:00Z',
  direction: 'request',
  channel: 'agent',
  userId: sender,
  payload: { messages: [{ role: 'user', content: [{ type: 'text', text }] }] },
})

const fromYou = (id: string, text: string): WireEntry => ({
  ...base,
  id,
  timestamp: '2026-12-08T14:58:00Z',
  direction: 'request',
  channel: 'web',
  payload: { messages: [{ role: 'user', content: [{ type: 'text', text }] }] },
})

/** The fold state at the most folded position, where a turn shows as a conversation. */
const foldedBundle: FoldBundle = {
  version: 1, level: 1, running: false, replaced: new Map(), anchor: null, pinned: [], overrides: null,
}

beforeEach(() => resetRenderersForTests())

it('an agent-sent message is not shown as the operator\u2019s own', () => {
  const [row] = messageRows('s1', [fromSession('0', 'hello from A', '20261208-145743-609-86ff')])
  expect(row).toMatchObject({ kind: 'message', from: 'session', text: 'hello from A' })
})

it('an agent-sent message names the session that sent it', () => {
  const [row] = messageRows('s1', [fromSession('0', 'hi', '20261208-145743-609-86ff')])
  // The id is the handle one would act on, so it is carried in full.
  expect(row?.kind === 'message' && row.sender).toBe('Session 20261208-145743-609-86ff')
})

it('the operator\u2019s own message is still theirs, beside one from a session', () => {
  const rows = messageRows('s1', [fromSession('0', 'from A', '20261208-1'), fromYou('1', 'from me')])
  expect(rows.map((r) => (r.kind === 'message' ? r.from : r.kind))).toEqual(['session', 'you'])
})

it('a session\u2019s message opens a turn, so the reply that follows belongs to it', () => {
  const rows = messageRows('s1', [
    fromSession('0', 'do the thing', '20261208-145743-609-86ff'),
    { ...base, id: '1', timestamp: '2026-12-08T14:59:00Z', direction: 'response', model: 'llama3.2', payload: { content: [{ type: 'text', text: 'done' }] } },
  ])
  const turns = groupTurns(rows)
  expect(turns).toHaveLength(1)
  expect(turns[0]!.opener).toMatchObject({ from: 'session', text: 'do the thing' })
  expect(turns[0]!.final).toMatchObject({ from: 'agent', text: 'done' })
})

it('a session\u2019s message stays on the page when the turn\u2019s work is folded away', () => {
  // At the most folded position a turn shows only what a reader is a party to:
  // their own message, the reply, and Seal's notices. A session's message is
  // one of those — it is not this turn's detail.
  const rows = messageRows('s1', [
    fromSession('0', 'keep me', '20261208-1'),
    { ...base, id: '1', timestamp: '2026-12-08T14:59:00Z', direction: 'response', model: 'llama3.2', payload: { content: [{ type: 'text', text: 'ok' }, { type: 'tool_use', id: 't1', name: 'READ_FILE', input: {} }] } },
  ])
  const shown = renderRows(groupTurns(rows), foldedBundle, 's1').map((r) => r.row.key)
  expect(shown).toContain('0-user')
})

it('a session\u2019s message is not offered back as something you wrote', () => {
  const failed: WireEntry = { ...base, id: '1', timestamp: '', direction: 'request', channel: 'agent', userId: '20261208-1', payload: { failure: { headline: 'x', cause: 'other', ref: 'r' } } }
  const rows = messageRows('s1', [fromSession('0', 'not yours', '20261208-1'), failed])
  expect(failedMessage(rows, '1-turn-failure')).toBeNull()
})

it('one of your own messages is still offered back after a failure', () => {
  const failed: WireEntry = { ...base, id: '1', timestamp: '', direction: 'request', channel: 'web', payload: { failure: { headline: 'x', cause: 'other', ref: 'r' } } }
  const rows = messageRows('s1', [fromYou('0', 'mine'), failed])
  expect(failedMessage(rows, '1-turn-failure')).toMatchObject({ text: 'mine' })
})
