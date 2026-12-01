import { fireEvent, render, screen, waitFor } from '@testing-library/react'
import { vi } from 'vitest'
import type { ProblemItem } from '../../core/api/problems'
import { ProblemCard } from './ProblemCard'

const item = (over: Partial<ProblemItem> = {}): ProblemItem => ({
  id: 'p1',
  source: { kind: 'session', id: 's1', label: null, available: true },
  cause: { code: 'provider-error', headline: 'raw server words' },
  startedBy: 'web',
  firstAt: '2026-11-30T10:00:00Z',
  lastAt: '2026-11-30T10:00:00Z',
  count: 1,
  sessionId: 's1',
  entryId: null,
  ref: 'r1',
  providerType: 'ollama',
  detail: null,
  resolved: null,
  reopenedAfter: null,
  ...over,
})

const now = Date.parse('2026-11-30T12:00:00Z')

it('says the fixed sentence, what failed and how it started; never "1 times"', () => {
  render(<ProblemCard item={item()} now={now} sessionTitle="Fix the build" />)
  expect(screen.getByRole('heading')).toHaveTextContent('The provider returned an error')
  expect(document.body).not.toHaveTextContent('raw server words')
  expect(document.body).toHaveTextContent('Session: Fix the build')
  expect(document.body).not.toHaveTextContent(/times/)
  expect(document.body).toHaveTextContent('Started in the web app')
  expect(screen.getByRole('link', { name: 'Open session' })).toHaveAttribute('href', '/sessions/s1')
})

it('shows nothing for an unrecorded start, and no link to a session that is gone', () => {
  render(<ProblemCard item={item({ startedBy: 'unknown', count: 3, source: { kind: 'session', id: 's1', label: 'x', available: false } })} now={now} />)
  expect(document.body).toHaveTextContent('happened 3 times')
  expect(document.body).not.toHaveTextContent(/Started|you|nobody/i)
  expect(screen.queryByRole('link')).toBeNull()
  expect(document.body).toHaveTextContent('Session no longer exists')
})

it('a problem without a session offers no link', () => {
  render(<ProblemCard item={item({ sessionId: null, source: { kind: 'schedule', id: 'j', label: 'nightly', available: true } })} now={now} />)
  expect(screen.queryByRole('link')).toBeNull()
  expect(document.body).toHaveTextContent('Schedule: nightly')
})

it('has no Details disclosure when the problem has no detail', () => {
  render(<ProblemCard item={item()} now={now} />)
  expect(screen.queryByRole('button', { name: /Details/ })).toBeNull()
})

it('shows the detail as plain text, with the reference, only once Details is opened', async () => {
  const detail = 'the provider returned HTTP 400: {"error":"unknown field stream_options"}\n<b>not markup</b>'
  render(<ProblemCard item={item({ detail })} now={now} />)
  const toggle = screen.getByRole('button', { name: /Details/ })
  expect(toggle).toHaveAttribute('aria-expanded', 'false')
  expect(document.body).not.toHaveTextContent('stream_options')
  fireEvent.click(toggle)
  expect(toggle).toHaveAttribute('aria-expanded', 'true')
  const block = screen.getByText(/unknown field stream_options/)
  expect(block.tagName).toBe('PRE')
  expect(block.textContent).toBe(detail)
  expect(block.querySelector('b')).toBeNull()
  expect(document.body).toHaveTextContent('Reference: r1')

  const writeText = vi.fn(() => Promise.resolve())
  Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText } })
  fireEvent.click(screen.getByRole('button', { name: 'Copy details' }))
  await waitFor(() => expect(writeText).toHaveBeenCalledWith(detail))
  expect(await screen.findByText('Copied')).toBeInTheDocument()

  fireEvent.click(toggle)
  expect(document.body).not.toHaveTextContent('stream_options')
})

it('says a resolved problem was marked resolved, or worked again, with the time and no other claim', () => {
  const at = '2026-11-30T11:05:00Z'
  const clock = new Date(Date.parse(at)).toTimeString().slice(0, 5)
  const { unmount } = render(<ProblemCard item={item({ resolved: { at, how: 'marked' } })} now={now} />)
  expect(screen.getByRole('img', { name: 'Resolved' })).toBeInTheDocument()
  expect(document.body).toHaveTextContent(`Marked resolved at ${clock}`)
  expect(document.body).not.toHaveTextContent(/you|by retry/i)
  unmount()
  render(<ProblemCard item={item({ resolved: { at, how: 'worked-again' } })} now={now} />)
  expect(document.body).toHaveTextContent(`Resolved: worked again at ${clock}`)
})

it('notes a problem that happened again after an earlier one was resolved', () => {
  const at = '2026-11-30T11:05:00Z'
  const clock = new Date(Date.parse(at)).toTimeString().slice(0, 5)
  render(<ProblemCard item={item({ reopenedAfter: at })} now={now} />)
  expect(screen.getByRole('img', { name: 'Unresolved' })).toBeInTheDocument()
  expect(document.body).toHaveTextContent(`Happened again after being resolved at ${clock}`)
})
