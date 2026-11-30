import { act, fireEvent, render, screen } from '@testing-library/react'
import type { Lists, SessionInfo } from '../../core/wire/session'
import { JumpTo } from './JumpTo'

const s = (id: string, title: string, lastActive: string): SessionInfo => ({
  id, lastActive, agent: null, model: 'm', runtime: 'r', channel: 'web', channelUserId: null, repoUrl: null,
  description: title, autoSummary: null, firstMessageSnippet: null, createdAt: lastActive, tokensUsed: null,
})
const lists = (sessions: SessionInfo[]): Lists => ({ tabSessions: [], recentSessions: sessions, archivedSessions: [], thinkingSessionIds: [], needsYouSessionIds: [] })

beforeEach(() => window.history.replaceState(null, '', '/'))

it('Ctrl K opens the search; typing filters titles; arrows and Enter open the chosen session by id', () => {
  render(<JumpTo lists={lists([s('a1', 'Telegram pairing flow', '2026-01-01T10:00:00Z'), s('b2', 'Telegram tests', '2026-01-01T09:00:00Z'), s('c3', 'Cron', '2026-01-01T08:00:00Z')])} />)
  fireEvent.keyDown(window, { key: 'k', ctrlKey: true })
  const box = screen.getByRole('combobox', { name: 'Search sessions and settings' })
  expect(box).toHaveFocus()
  fireEvent.change(box, { target: { value: 'tele' } })
  expect(screen.getAllByRole('option').map((o) => o.textContent)).toEqual([
    expect.stringContaining('Telegram pairing flow'), expect.stringContaining('Telegram tests'),
  ])
  expect(screen.getByRole('status')).toHaveTextContent('2 results for "tele"')
  fireEvent.keyDown(box, { key: 'ArrowDown' })
  expect(screen.getByRole('option', { name: /Telegram tests/ })).toHaveAttribute('aria-selected', 'true')
  fireEvent.keyDown(box, { key: 'Enter' })
  expect(window.location.pathname).toBe('/sessions/b2')
  expect(screen.queryByRole('combobox')).toBeNull()
  expect(screen.getByRole('button', { name: /Jump to/ })).toBeInTheDocument()
})

it('the chosen session stays chosen when a new session arrives at the top', () => {
  const a = s('a1', 'Alpha', '2026-01-01T10:00:00Z'), b = s('b2', 'Beta', '2026-01-01T09:00:00Z')
  const { rerender } = render(<JumpTo lists={lists([a, b])} />)
  fireEvent.click(screen.getByRole('button', { name: /Jump to/ }))
  fireEvent.keyDown(screen.getByRole('combobox'), { key: 'ArrowDown' })
  act(() => rerender(<JumpTo lists={lists([s('n0', 'Newest', '2026-01-01T11:00:00Z'), a, b])} />))
  expect(screen.getByRole('option', { name: /Beta/ })).toHaveAttribute('aria-selected', 'true')
  expect(screen.getByRole('option', { name: /Newest/ })).toHaveAttribute('aria-selected', 'false')
})
