import { fireEvent, render, screen } from '@testing-library/react'
import type { MessageRow as Row } from '../../core/transcript/messages'
import { MessageRow } from './MessageRow'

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

it('a reply a fork can start at offers Fork, which hands over the point', () => {
  const asked: number[] = []
  render(<MessageRow row={{ ...reply, forkAt: 4 }} agent="seal-coder" onFork={(at) => asked.push(at)} />)
  fireEvent.click(screen.getByRole('button', { name: 'Fork the session at this reply' }))
  expect(asked).toEqual([4])
})

it('offers no Fork where a fork cannot start, or when Seal cannot fork', () => {
  const { rerender } = render(<MessageRow row={reply} agent="seal-coder" onFork={() => {}} />)
  expect(screen.queryByRole('button', { name: /Fork/ })).toBeNull()
  rerender(<MessageRow row={{ ...reply, forkAt: 4 }} agent="seal-coder" />)
  expect(screen.queryByRole('button', { name: /Fork/ })).toBeNull()
})

it('thinking is closed under a Thinking button and opens to its text', () => {
  render(<MessageRow row={{ ...reply, thinking: ['First I check the tests.'] }} agent="seal-coder" />)
  expect(screen.queryByText('First I check the tests.')).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: 'Thinking' }))
  expect(screen.getByText('First I check the tests.')).toBeInTheDocument()
})
