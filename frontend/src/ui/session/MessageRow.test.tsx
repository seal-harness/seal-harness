import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import type { MessageRow as Row } from '../../core/transcript/messages'
import { MessageRow } from './MessageRow'
import { ForkContext } from './RowTools'

const at = new Date(2026, 11, 1, 14, 6).toISOString()
const reply: Row = {
  kind: 'message', key: '1', entry: '1', from: 'agent', sender: null, at, model: 'gemma4:31b', tokens: null,
  text: 'The five new tests fail as expected. Next I', streaming: false,
}

it('a stopped reply keeps its text and says it was stopped, and when', () => {
  render(<MessageRow row={{ ...reply, stopped: true }} agent="seal-coder" />)
  const row = screen.getByRole('article', { name: 'Message from seal-coder' })
  expect(row).toHaveTextContent('The five new tests fail as expected. Next I')
  expect(row).toHaveTextContent("Stopped at 14:06The reply is incomplete. Work already done isn't undone.")
})

it('a finished reply says nothing about stopping', () => {
  render(<MessageRow row={reply} agent="seal-coder" />)
  expect(screen.getByRole('article')).not.toHaveTextContent(/stopped/i)
})

const branch = (ui: React.ReactNode) =>
  render(<ForkContext.Provider value={(at) => ({ page: 'fork', id: 's1', at })}>{ui}</ForkContext.Provider>)

it.each([
  ['a reply', reply],
  ['your message', { ...reply, from: 'you' as const, sender: 'You' }],
])('%s offers "Branch session from here" with the branch icon, a link to the fork draft at its point', (_, row) => {
  window.history.replaceState(null, '', '/sessions/s1')
  branch(<MessageRow row={{ ...row, forkAt: 4 }} agent="seal-coder" />)
  const link = screen.getByRole('link', { name: 'Branch session from here' })
  expect(link).toHaveAttribute('title', 'Branch session from here')
  expect(link).toHaveAttribute('href', '/sessions/s1/fork/4')
  expect(link.querySelector('svg[data-icon="branch"]')).not.toBeNull()
  expect(link).not.toHaveTextContent(/\S/)
  fireEvent.click(link)
  expect(window.location.pathname).toBe('/sessions/s1/fork/4')
})

it('offers no branch where a fork cannot start, or when Seal cannot fork', () => {
  branch(<MessageRow row={reply} agent="seal-coder" />)
  expect(screen.queryByRole('link', { name: /Branch/ })).toBeNull()
  cleanup()
  render(<MessageRow row={{ ...reply, forkAt: 4 }} agent="seal-coder" />)
  expect(screen.queryByRole('link', { name: /Branch/ })).toBeNull()
})

it('thinking is closed under a Thinking button and opens to its text', () => {
  const thought = 'First I check the tests.\nThen the parser.'
  render(<MessageRow row={{ ...reply, thinking: [thought] }} agent="seal-coder" />)
  expect(screen.queryByText(/Then the parser/)).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: /^Thinking\s*First I check the tests\./ }))
  expect(screen.getByText(/Then the parser/)).toBeInTheDocument()
})

it('closed, a thinking box previews the first line of what was thought', () => {
  const thought = 'Let me read the composer before changing it.\n\nIt handles Enter in a keydown handler.'
  render(<MessageRow row={{ ...reply, thinking: [thought] }} agent="seal-coder" />)
  const toggle = screen.getByRole('button', { name: /^Thinking/ })
  expect(toggle).toHaveTextContent('Let me read the composer before changing it. \u2026')
  expect(toggle).not.toHaveTextContent('It handles Enter')
})

it('a message from an earlier day shows its date, not only the time', () => {
  render(<MessageRow row={{ ...reply, at: new Date(2026, 0, 2, 9, 5).toISOString() }} agent="seal-coder" />)
  expect(screen.getByRole('article')).toHaveTextContent('2026-01-02 09:05')
})

it('a note from Seal is one small line, with no fork', () => {
  const note: Row = { kind: 'message', key: 'm-model', entry: 'm', from: 'seal', sender: 'Seal', at, model: null, tokens: null, text: 'Model changed to fake:latest (ollama)', note: true, streaming: false }
  branch(<MessageRow row={note} agent="seal-coder" />)
  const row = screen.getByRole('article', { name: 'Model changed to fake:latest (ollama)' })
  expect(row).toHaveTextContent('Model changed to fake:latest (ollama)')
  expect(screen.queryByRole('link', { name: /Branch/ })).toBeNull()
})

it('your message is marked as yours, so the transcript can put it on the right', () => {
  render(<MessageRow row={{ ...reply, from: 'you', sender: 'You' }} agent="seal-coder" />)
  expect(screen.getByRole('article')).toHaveClass('msg', 'is-you')
})

// A message another session sent with SESSION_SEND: it must not wear the
// operator's right edge, and it must say which session wrote it.
it('another session\u2019s message sits at the left, not on the operator\u2019s right edge', () => {
  render(<MessageRow row={{ ...reply, from: 'session', sender: 'Session 20261208-145743-609-86ff', text: 'hello from A' }} agent="seal-coder" />)
  const row = screen.getByRole('article')
  expect(row).toHaveClass('msg', 'is-session')
  expect(row).not.toHaveClass('is-you')
  expect(row).toHaveTextContent('Session 20261208-145743-609-86ff')
})

it('says a message came from another session, and which one, to a screen reader', () => {
  render(<MessageRow row={{ ...reply, from: 'session', sender: 'Session 20261208-145743-609-86ff', text: 'hi' }} agent="seal-coder" />)
  expect(screen.getByRole('article')).toHaveAccessibleName('Message from another session, Session 20261208-145743-609-86ff')
})

it.each([
  ['a reply', reply],
  ['a note from Seal', { kind: 'message' as const, key: 'm-model', entry: 'm', from: 'seal' as const, sender: 'Seal', at, model: null, tokens: null, text: 'Model changed', note: true as const, streaming: false }],
])('%s is not marked as yours: it stays on the left', (_, row) => {
  render(<MessageRow row={row} agent="seal-coder" />)
  expect(screen.getByRole('article')).not.toHaveClass('is-you')
})
