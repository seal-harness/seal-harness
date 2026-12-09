import type { WireEntry } from '../wire/entry'
import type { SessionInfo } from '../wire/session'
import { messageRows } from './messages'
import { resetRenderersForTests } from './rows'
import { groupTurns } from './turns'
import { renderRows, type RenderedRow } from './render'
import type { FoldBundle } from './overrides'
import { failedMessage } from '../drafts/sendAgain'
import { isChosenAgentName, labelFor, originOf, senderLabel, senderTitle } from './origin'

/**
 * A message another session sent with SESSION_SEND arrives as a user-role
 * message whose entry records channel "agent" and the sender as the user id.
 * It is not the operator's: the transcript must say who it is from, and must
 * not treat it as the reader's own.
 */

const base = { harness: null, model: null, convLen: null, channel: null, userId: null, internal: null, raw: '' }

const sender = '20261208-145743-609-86ff'

const fromSession = (id: string, text: string, from: string): WireEntry => ({
  ...base,
  id,
  timestamp: '2026-12-08T14:57:00Z',
  direction: 'request',
  channel: 'agent',
  userId: from,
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

const info = (over: Partial<SessionInfo> = {}): SessionInfo => ({
  id: sender, agent: 'seal-coder', model: 'llama3.2', runtime: 'session:ollama',
  channel: 'web', channelUserId: null, repoUrl: null, description: null, autoSummary: null,
  firstMessageSnippet: null, createdAt: '', lastActive: '', tokensUsed: null, tokensTotal: null,
  lastEntryId: null, lastEntryAt: null, mark: 'active', ...over,
})

beforeEach(() => resetRenderersForTests())
const shape = (rows: readonly RenderedRow[]) => rows.map((r) => r.row.key)

it('an agent-sent message is not shown as the operator\u2019s own', () => {
  const [row] = messageRows('s1', [fromSession('0', 'hello from A', sender)])
  expect(row).toMatchObject({ kind: 'message', from: 'session', text: 'hello from A' })
})

// The transcript renderer labels a user-role message from its channel and
// user id. For a message no person wrote, "You · agent:<sid>" is wrong on both
// counts: not the operator, and the channel is not something to show.
it.each([
  ['a chosen agent name', 'seal-coder'],
  ['the session id alone', null],
])('an agent-sent message is labelled by its sender, never as You (%s)', (_, agent) => {
  const msg = { id: '0-user', agentName: labelFor({ channel: 'agent', userId: sender, agent, title: null }) }
  expect(msg.agentName).not.toContain('You')
  expect(msg.agentName).not.toContain('agent:')
})

it('names the session and its agent when the sender has both', () => {
  expect(labelFor({ channel: 'agent', userId: sender, agent: 'seal-coder', title: 'Refactor the transcript renderer' }))
    .toBe('Refactor the transcript renderer · seal-coder')
})

it('names what it can when the sender has only an agent', () => {
  expect(labelFor({ channel: 'agent', userId: sender, agent: 'seal-coder', title: null })).toBe('seal-coder')
})

it('leaves an ordinary chat-channel message labelled as before', () => {
  expect(labelFor({ channel: 'telegram', userId: '12345', agent: null, title: null })).toBe('Telegram · 12345')
})

it('carries the sending session\u2019s id, so it can still be acted on', () => {
  const [row] = messageRows('s1', [fromSession('0', 'hi', sender)])
  expect(row?.kind === 'message' && row.origin).toMatchObject({ id: sender })
})

describe('what a message from another session is labelled', () => {
  it('uses the name a person gave the session, over everything else', () => {
    expect(senderLabel(originOf(info({ description: 'Migrating the parser' }), sender))).toBe('Migrating the parser')
  })

  it('names the agent that sent it when the session has no name', () => {
    expect(senderLabel(originOf(info({ agent: 'seal-coder' }), sender))).toBe('seal-coder')
  })

  it('falls back to the session id when nothing else names the sender', () => {
    expect(senderLabel(originOf(info({ agent: null }), sender))).toBe(`Session ${sender}`)
  })

  // The rail names a session by `sessionTitle`, which falls through to the
  // first message. A transcript that skipped that step and showed the raw id
  // was naming the same session two different ways — and the id is precisely
  // the thing nobody can read.
  it('uses the first message, as the rail does, when nothing else names it', () => {
    const o = originOf(info({ agent: null, firstMessageSnippet: 'gpu run finished' }), sender)
    expect(senderLabel(o)).toBe('gpu run finished')
  })

  it('still prefers a name someone gave over the first message', () => {
    const o = originOf(info({ description: 'Parser migration review', firstMessageSnippet: 'gpu run finished' }), sender)
    expect(senderLabel(o)).toBe('Parser migration review')
  })


  // A repo-defined agent derives its name from the agent id when its def has
  // none (`vtag--architect-agent` → `vtag/Architect Agent`), so it says nothing
  // a reader can use. Show the session instead.
  it('does not lead with a name that was derived from a def rather than chosen', () => {
    expect(senderLabel(originOf(info({ agent: 'vtag/Architect Agent' }), sender))).toBe(`Session ${sender}`)
  })

  it('says plainly who it is from when the session cannot be found', () => {
    expect(senderLabel(originOf(undefined, sender))).toBe(`Session ${sender}`)
    expect(senderLabel(undefined)).toBe('Another session')
  })
})

describe('which agent names were chosen rather than derived', () => {
  it.each([
    ['seal-coder', true],
    ['Maya', true],
    ['Project (agents.md)', false],
    ['vtag/Architect Agent', false],
    ['my-repo/seal-coder', false],
  ])('%s → chosen: %s', (name, chosen) => {
    expect(isChosenAgentName(name)).toBe(chosen)
  })
})

// The lists arrive on their own schedule — after the transcript, and a name can
// change at any time — so the label is NOT resolved into the row. The row
// carries the id; the page resolves it through the live lists while rendering.
it('leaves the sender\u2019s name to the page, so a late or renamed list still shows', () => {
  const [row] = messageRows('s1', [fromSession('0', 'hi', sender)])
  expect(row?.kind === 'message' && row.origin).toEqual({ id: sender, title: null, agent: null })
  // Whatever the lists say now is what the row shows, because nothing was cached.
  expect(senderLabel(originOf(info({ description: 'Renamed later' }), sender))).toBe('Renamed later')
})

it('resolves the sender through the lists the page holds', () => {
  const o = originOf(info({ id: sender, description: 'Migrating the parser', agent: 'seal-coder' }), sender)
  expect(o).toEqual({ id: sender, title: 'Migrating the parser', agent: 'seal-coder' })
  expect(senderTitle(o)).toBe(`Migrating the parser (session ${sender})`)
})

it('the operator\u2019s own message is still theirs, beside one from a session', () => {
  const rows = messageRows('s1', [fromSession('0', 'from A', sender), fromYou('1', 'from me')])
  expect(rows.map((r) => (r.kind === 'message' ? r.from : r.kind))).toEqual(['session', 'you'])
})

it('a session\u2019s message opens a turn, so the reply that follows belongs to it', () => {
  const rows = messageRows('s1', [
    fromSession('0', 'do the thing', sender),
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
    fromSession('0', 'keep me', sender),
    { ...base, id: '1', timestamp: '2026-12-08T14:59:00Z', direction: 'response', model: 'llama3.2', payload: { content: [{ type: 'text', text: 'ok' }, { type: 'tool_use', id: 't1', name: 'READ_FILE', input: {} }] } },
  ])
  expect(shape(renderRows(groupTurns(rows), foldedBundle, 's1'))).toContain('0-user')
})

it('a session\u2019s message is not offered back as something you wrote', () => {
  const failed: WireEntry = { ...base, id: '1', timestamp: '', direction: 'request', channel: 'agent', userId: sender, payload: { failure: { headline: 'x', cause: 'other', ref: 'r' } } }
  const rows = messageRows('s1', [fromSession('0', 'not yours', sender), failed])
  expect(failedMessage(rows, '1-turn-failure')).toBeNull()
})

it('one of your own messages is still offered back after a failure', () => {
  const failed: WireEntry = { ...base, id: '1', timestamp: '', direction: 'request', channel: 'web', payload: { failure: { headline: 'x', cause: 'other', ref: 'r' } } }
  const rows = messageRows('s1', [fromYou('0', 'mine'), failed])
  expect(failedMessage(rows, '1-turn-failure')).toMatchObject({ text: 'mine' })
})
