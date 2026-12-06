import { fireEvent, render, screen, within } from '@testing-library/react'
import { createFakePorts } from '../../core/connection/fakePorts'
import { createStore } from '../../core/store'
import type { Unread } from '../../core/sessions/unread'
import type { Lists, SessionInfo } from '../../core/wire/session'
import { PortsProvider } from '../bind/core'
import { SessionRail } from './SessionRail'

const s = (id: string, p: Partial<SessionInfo> = {}): SessionInfo => ({
  id, agent: 'reviewer', model: 'llama3', runtime: 'session:ollama', channel: null, channelUserId: null, repoUrl: 'https://github.com/acme/widgets.git',
  description: `A rather long title for session ${id} that will not fit`, autoSummary: null, firstMessageSnippet: null,
  createdAt: '2026-11-30T10:00:00Z', lastActive: '2026-11-30T10:00:00Z', tokensUsed: null, tokensTotal: null,
  lastEntryId: '4', lastEntryAt: '2026-11-30T10:00:00Z', machine: 'local', mark: 'active', ...p,
})

const lists: Lists = { tabSessions: [], recentSessions: [s('a'), s('b')], archivedSessions: [], workingSessionIds: [], needsYouSessionIds: [] }

function show(unreadIds: string[] = [], counts: Record<string, number> = {}) {
  const fake = createFakePorts()
  const unread: Unread = { get: () => 0, subscribe: () => () => {}, isUnread: (x) => unreadIds.includes(x.id) }
  const view = render(
    <PortsProvider ports={fake.ports}>
      <SessionRail lists={lists} unread={unread} counts={createStore<Readonly<Record<string, number>>>(counts)} now={Date.parse('2026-11-30T10:05:00Z')} />
    </PortsProvider>,
  )
  return { fake, view }
}

const row = (id: string) => screen.getByRole('link', { name: new RegExp(`session ${id} `) })

it('a row shows its whole title as a tooltip', () => {
  show()
  expect(within(row('a')).getByText(/A rather long title for session a/)).toHaveAttribute('title', 'A rather long title for session a that will not fit')
})

it('what each row shows can be chosen and ordered, and the choice is kept', () => {
  const { fake, view } = show()
  expect(row('a')).toHaveTextContent('Web · widgets')
  fireEvent.click(screen.getByRole('button', { name: /^Row details/ }))
  const panel = screen.getByRole('group', { name: 'Details on each row' })
  fireEvent.click(within(panel).getByRole('checkbox', { name: 'Model' }))
  fireEvent.click(within(panel).getByRole('checkbox', { name: 'Agent' }))
  fireEvent.click(within(panel).getByRole('checkbox', { name: 'Where it came from' }))
  expect(row('a')).toHaveTextContent('widgets · llama3 · reviewer')
  fireEvent.click(within(panel).getByRole('button', { name: 'Move Agent up' }))
  expect(row('a')).toHaveTextContent('widgets · reviewer · llama3')
  // The last field shown can't be turned off.
  fireEvent.click(within(panel).getByRole('checkbox', { name: 'Repository' }))
  fireEvent.click(within(panel).getByRole('checkbox', { name: 'Model' }))
  fireEvent.click(within(panel).getByRole('checkbox', { name: 'Machine' }))
  expect(within(panel).getByRole('checkbox', { name: 'Agent' })).toBeDisabled()
  fireEvent.keyDown(panel, { key: 'Escape' })
  expect(screen.queryByRole('group', { name: 'Details on each row' })).toBeNull()
  view.unmount()
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail lists={lists} unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }} now={0} />
    </PortsProvider>,
  )
  expect(row('a')).toHaveTextContent('reviewer')
  expect(row('a')).not.toHaveTextContent('widgets')
})

it('an unread session shows how many replies came while it was out of sight', () => {
  show(['a'], { a: 3, b: 2 })
  expect(within(row('a')).getByLabelText('3 new replies')).toHaveTextContent('3')
  // Read sessions show no number.
  expect(within(row('b')).queryByLabelText(/new repl/)).toBeNull()
})

it("a row shows its tab's character; a session a harness works in is listed once, under the harness", () => {
  const tab = (index: number, kind: string, sessionId: string) =>
    ({ index, kind, label: kind === 'harness' ? 'hx' : null, status: 'running', sessionId, edited: false, stale: false, origin: null, attachCommand: null })
  const withTabs: Lists = { ...lists, recentSessions: [s('a'), s('b'), s('c')], tabs: [tab(10, 'session:ai', 'a'), tab(2, 'harness', 'b')] }
  render(
    <PortsProvider ports={createFakePorts().ports}>
      <SessionRail lists={withTabs} unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }} now={0} />
    </PortsProvider>,
  )
  expect(within(row('a')).getByRole('img', { name: 'Tab a' })).toHaveAttribute('title', 'Tab a. From Telegram or Signal: /a <message>')
  expect(within(row('c')).queryByRole('img', { name: /^Tab / })).toBeNull()
  const b = screen.getAllByRole('link', { name: /session b / })
  expect(b.map((x) => x.getAttribute('href'))).toEqual(['/sessions/harness/2'])
  expect(within(b[0]!).getByRole('img', { name: 'Tab 2' })).toBeInTheDocument()
})

it('while live updates are down the list says as of when it is shown', () => {
  const fake = createFakePorts()
  const unread: Unread = { get: () => 0, subscribe: () => () => {}, isUnread: () => false }
  const since = new Date(2026, 10, 30, 9, 41).toISOString()
  const { rerender } = render(
    <PortsProvider ports={fake.ports}>
      <SessionRail lists={lists} unread={unread} now={0} shownAsOf={since} />
    </PortsProvider>,
  )
  const nav = screen.getByRole('navigation', { name: 'Sessions' })
  expect(nav).toHaveTextContent('Shown as of 09:41. Updates again once live updates are back.')
  rerender(
    <PortsProvider ports={fake.ports}>
      <SessionRail lists={lists} unread={unread} now={0} shownAsOf={null} />
    </PortsProvider>,
  )
  expect(nav).not.toHaveTextContent('Shown as of')
})

it('Active tabs comes first: what waits for you or finished unseen above what is still working; the rest is Idle', () => {
  const tab = (index: number, sessionId: string) =>
    ({ index, kind: 'session:ai', label: null, status: 'running', sessionId, edited: false, stale: false, origin: null, attachCommand: null })
  // The working session is the newest, so newest-first alone would put it on top.
  const withTabs: Lists = {
    tabSessions: [s('w', { lastActive: '2026-11-30T10:04:00Z' }), s('u', { lastActive: '2026-11-30T10:01:00Z' }), s('n', { lastActive: '2026-11-30T09:00:00Z' }), s('r', { lastActive: '2026-11-30T10:03:00Z' })],
    recentSessions: [s('old')], archivedSessions: [], workingSessionIds: ['w', 'n'], needsYouSessionIds: ['n'],
    tabs: [tab(0, 'w'), tab(1, 'u'), tab(2, 'n'), tab(3, 'r')],
  }
  render(
    <PortsProvider ports={createFakePorts().ports}>
      <SessionRail lists={withTabs} unread={{ get: () => 0, subscribe: () => () => {}, isUnread: (x) => x.id === 'u' }} now={Date.parse('2026-11-30T10:05:00Z')} />
    </PortsProvider>,
  )
  const nav = screen.getByRole('navigation', { name: 'Sessions' })
  const headings = Array.from(nav.querySelectorAll('.rail-group')).map((h) => h.firstElementChild?.textContent)
  expect(headings).toEqual(['Active tabs', 'Idle'])
  expect(headings).not.toContain('Working')
  const order = within(nav).getAllByRole('link', { name: /session \w+ / }).map((a) => /session (\w+) /.exec(a.textContent ?? '')?.[1])
  expect(order).toEqual(['n', 'u', 'r', 'w', 'old'])
  expect(within(row('n')).getByRole('img', { name: 'Needs you' })).toBeInTheDocument()
  expect(within(row('u')).getByRole('img', { name: 'Idle, unread' })).toBeInTheDocument()
  expect(within(row('w')).getByRole('img', { name: 'Working' })).toBeInTheDocument()
  expect(within(row('w')).getByRole('img', { name: 'Tab 0' })).toBeInTheDocument()
})

it('a row is a link to its session; Ctrl or Cmd click opens it the browser\'s way, a plain click in the app', () => {
  window.history.replaceState(null, '', '/')
  show()
  expect(row('a')).toHaveAttribute('href', '/sessions/a')
  expect(fireEvent.click(row('a'), { ctrlKey: true })).toBe(true)
  expect(fireEvent.click(row('a'), { metaKey: true })).toBe(true)
  expect(window.location.pathname).toBe('/')
  expect(fireEvent.click(row('a'))).toBe(false)
  expect(window.location.pathname).toBe('/sessions/a')
  const add = screen.getByRole('link', { name: 'New session' })
  expect(add).toHaveAttribute('href', '/')
  expect(fireEvent.click(add, { ctrlKey: true })).toBe(true)
})
