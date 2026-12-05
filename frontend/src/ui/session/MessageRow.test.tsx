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
  render(<MessageRow row={{ ...reply, thinking: ['First I check the tests.'] }} agent="seal-coder" />)
  expect(screen.queryByText('First I check the tests.')).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: 'Thinking' }))
  expect(screen.getByText('First I check the tests.')).toBeInTheDocument()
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

it('changing show on a mounted reply does not break the render (hooks stay in order)', () => {
  // The view toggle flips `show` on rows that are already mounted. A hook after
  // the early return would change the hook count and blank the page.
  const thinking = { ...reply, thinking: ['First I check the tests.'] }
  const { rerender } = render(<MessageRow row={thinking} agent="seal-coder" show={false} />)
  expect(screen.queryByRole('button', { name: 'Thinking' })).toBeNull()
  rerender(<MessageRow row={thinking} agent="seal-coder" show open />)
  expect(screen.getByRole('button', { name: 'Thinking' })).toBeInTheDocument()
  expect(screen.getByText('First I check the tests.')).toBeInTheDocument()
  rerender(<MessageRow row={thinking} agent="seal-coder" show={false} />)
  expect(screen.queryByRole('button', { name: 'Thinking' })).toBeNull()
})
