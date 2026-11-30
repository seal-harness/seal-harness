import { render, screen } from '@testing-library/react'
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
