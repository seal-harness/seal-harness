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
  lastEntryId: '4', lastEntryAt: '2026-11-30T10:00:00Z', machine: 'local', ...p,
})

// The rail groups from `statusSections`, the total projection the server sends.
const lists: Lists = {
  tabSessions: [], recentSessions: [s('a'), s('b')], archivedSessions: [], workingSessionIds: [], needsYouSessionIds: [],
  statusSections: [{ status: 'active', sessions: [s('a'), s('b')] }],
}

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
  const rows = [s('a'), s('b'), s('c')]
  const withTabs: Lists = {
    ...lists, recentSessions: rows, tabs: [tab(10, 'session:ai', 'a'), tab(2, 'harness', 'b')],
    statusSections: [{ status: 'active', sessions: rows }],
  }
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

it('sections are the four statuses: Active first, then the parked folds, with no Idle', () => {
  const tab = (index: number, sessionId: string) =>
    ({ index, kind: 'session:ai', label: null, status: 'running', sessionId, edited: false, stale: false, origin: null, attachCommand: null })
  // The working session is the newest, so newest-first alone would put it on top.
  const active = [s('w', { lastActive: '2026-11-30T10:04:00Z' }), s('u', { lastActive: '2026-11-30T10:01:00Z' }), s('n', { lastActive: '2026-11-30T09:00:00Z' }), s('r', { lastActive: '2026-11-30T10:03:00Z' })]
  const withTabs: Lists = {
    tabSessions: active, recentSessions: [], archivedSessions: [], workingSessionIds: ['w', 'n'], needsYouSessionIds: ['n'],
    tabs: [tab(0, 'w'), tab(1, 'u'), tab(2, 'n'), tab(3, 'r')],
    statusSections: [
      { status: 'active', sessions: active },
      { status: 'backlog', sessions: [s('p', { sessionStatus: 'backlog' })] },
      { status: 'done', sessions: [s('d', { sessionStatus: 'done' })] },
    ],
  }
  render(
    <PortsProvider ports={createFakePorts().ports}>
      <SessionRail lists={withTabs} unread={{ get: () => 0, subscribe: () => () => {}, isUnread: (x) => x.id === 'u' }} now={Date.parse('2026-11-30T10:05:00Z')} />
    </PortsProvider>,
  )
  const nav = screen.getByRole('navigation', { name: 'Sessions' })
  // Four sections exist; only Active is expanded, so only its rows render.
  const headings = Array.from(nav.querySelectorAll('.rail-group')).map((h) => h.firstElementChild?.textContent)
  expect(headings).toEqual(['Active', 'Backlog (1)', 'Done (1)'])
  expect(headings).not.toContain('Idle')
  expect(headings).not.toContain('Archived')
  const order = within(nav).getAllByRole('link', { name: /session \w+ / }).map((a) => /session (\w+) /.exec(a.textContent ?? '')?.[1])
  // needs-you first, then unread, then the rest newest-first, working last.
  expect(order).toEqual(['n', 'u', 'r', 'w'])
  expect(within(row('n')).getByRole('img', { name: 'Needs you' })).toBeInTheDocument()
  // The leading mark is ACTIVITY, never status: an Active row with nothing to
  // report must not be labelled "Idle" while it sits in a section called Active.
  expect(within(row('u')).getByRole('img', { name: 'Unread reply' })).toBeInTheDocument()
  expect(within(row('r')).getByRole('img', { name: 'No activity' })).toBeInTheDocument()
  expect(within(row('w')).getByRole('img', { name: 'Working' })).toBeInTheDocument()
  expect(within(row('w')).getByRole('img', { name: 'Tab 0' })).toBeInTheDocument()
})

// Requirement 3 and 5, through the rendered menu: a row offers every status but
// its own, and the trigger names the session and its current status.
it('every session row carries a status menu that omits the row’s own status', () => {
  render(
    <PortsProvider ports={createFakePorts().ports}>
      <SessionRail lists={lists} unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }} now={0} />
    </PortsProvider>,
  )
  const trigger = screen.getByRole('button', { name: /Change status for .*session a.*(currently Active)/ })
  expect(trigger).toHaveAttribute('aria-haspopup', 'menu')
  fireEvent.click(trigger)
  const menu = screen.getByRole('menu')
  const items = within(menu).getAllByRole('menuitem').map((b) => b.textContent)
  expect(items).toEqual(['Backlog', 'Done', 'Canceled'])
  expect(items).not.toContain('Active')
})

// The section holding a session that waits for a person opens itself, or its
// collapsed header carries the marker: status and turns are orthogonal, so a
// parked session can be mid-turn and asking a question.
// Requirement 4, rendered: choosing a status moves the row out of Active AT
// ONCE, before the server has answered. This is the test that catches a model
// computed in a component that does not subscribe to the optimistic store --
// the row would sit in Active until an unrelated re-render.
it('choosing a status moves the row at once, and a refusal reports it', async () => {
  const fake = createFakePorts()
  // The status route never settles: the only thing that can move the row is the
  // optimistic value, not a server response.
  let settle: ((r: { status: number; body: unknown }) => void) | undefined
  fake.answerHttp((req) =>
    req.path.endsWith('/status')
      ? new Promise((resolve) => { settle = resolve })
      : { status: 200, body: null })
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail lists={lists} unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }} now={0} />
    </PortsProvider>,
  )
  const nav = screen.getByRole('navigation', { name: 'Sessions' })
  fireEvent.click(screen.getByRole('button', { name: /Change status for .*session a/ }))
  fireEvent.click(screen.getByRole('menuitem', { name: 'Backlog' }))
  // It has left Active and the Backlog fold now holds it.
  expect(within(nav).queryByRole('link', { name: /session a / })).toBeNull()
  expect(within(nav).getByRole('button', { name: /Backlog \(1\)/ })).toBeInTheDocument()

  // The server refuses: the row comes back to Active and the rail says why.
  settle?.({ status: 400, body: { error: 'nope' } })
  await screen.findByRole('status')
  expect(screen.getByRole('status')).toHaveTextContent(/refused|did not save/i)
})

it('a collapsed fold says how many of its sessions are waiting for you', () => {
  const rows = [s('p', { sessionStatus: 'backlog' })]
  const l: Lists = {
    ...lists, tabSessions: [], recentSessions: [], archivedSessions: [], needsYouSessionIds: ['p'],
    statusSections: [{ status: 'backlog', sessions: rows }],
  }
  render(
    <PortsProvider ports={createFakePorts().ports}>
      <SessionRail lists={l} unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }} now={0} />
    </PortsProvider>,
  )
  expect(screen.getByRole('img', { name: '1 waiting for you' })).toBeInTheDocument()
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

// Requirement 9, rendered: the window control at the foot of the rail. The
// session fixture's `lastActive` is 2026-11-30, so a `now` weeks later is needed
// for `today` to hide it.
const LONG_AGO = Date.parse('2027-06-01T12:00:00Z')

const radio = (name: string) => within(screen.getByRole('radiogroup', { name: 'Show history' })).getByRole('radio', { name })

function showAt(list: Lists, now: number) {
  const fake = createFakePorts()
  const unread: Unread = { get: () => 0, subscribe: () => () => {}, isUnread: () => false }
  const view = render(
    <PortsProvider ports={fake.ports}>
      <SessionRail lists={list} unread={unread} now={now} />
    </PortsProvider>,
  )
  return { fake, view }
}

it('the rail offers a Show history group of four, All chosen, even when it lists nothing', () => {
  showAt({ ...lists, recentSessions: [], statusSections: [] }, LONG_AGO)
  const group = screen.getByRole('radiogroup', { name: 'Show history' })
  const choices = within(group).getAllByRole('radio').map((r) => r.textContent ?? r.getAttribute('aria-label'))
  expect(choices).toEqual(['Today', 'This week', 'This month', 'All'])
  expect(radio('All')).toBeChecked()
  expect(radio('Today')).not.toBeChecked()
  // An account with no sessions at all says so, and must NOT be told the window
  // is empty: these are two different states.
  expect(screen.getByText(/No sessions yet/)).toBeInTheDocument()
  expect(screen.queryByText(/Nothing in this window/)).toBeNull()
})

it('choosing Today hides an old Done session and says so; choosing All brings it back', () => {
  const list: Lists = {
    ...lists,
    recentSessions: [], tabSessions: [], archivedSessions: [],
    statusSections: [{ status: 'done', sessions: [s('d', { sessionStatus: 'done' })] }],
  }
  showAt(list, LONG_AGO)
  // The Done fold is closed, so open it to see the rows it holds.
  fireEvent.click(screen.getByRole('button', { name: /Done \(1\)/ }))
  expect(row('d')).toBeInTheDocument()
  fireEvent.click(radio('Today'))
  expect(screen.queryByRole('link', { name: /session d / })).toBeNull()
  // The filtered-empty copy is announced, and it is NOT the "no sessions" copy.
  expect(screen.getByRole('status')).toHaveTextContent('Nothing in this window. Show all history.')
  expect(screen.queryByText(/No sessions yet/)).toBeNull()
  fireEvent.click(radio('All'))
  // Widening brings the row back, and the fold the person opened is still open.
  expect(row('d')).toBeInTheDocument()
  expect(screen.getByRole('button', { name: /Done \(1\)/ })).toHaveAttribute('aria-expanded', 'true')
  expect(screen.queryByText(/Nothing in this window/)).toBeNull()
})

it('a Backlog session stays listed at Today', () => {
  const list: Lists = {
    ...lists,
    recentSessions: [], tabSessions: [], archivedSessions: [],
    statusSections: [{ status: 'backlog', sessions: [s('p', { sessionStatus: 'backlog' })] }],
  }
  showAt(list, LONG_AGO)
  fireEvent.click(radio('Today'))
  fireEvent.click(screen.getByRole('button', { name: /Backlog \(1\)/ }))
  expect(row('p')).toBeInTheDocument()
  expect(screen.queryByText(/Nothing in this window/)).toBeNull()
})

it('the choice is kept in this browser, so it survives a remount', () => {
  const { fake, view } = showAt(lists, LONG_AGO)
  fireEvent.click(radio('This month'))
  view.unmount()
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail lists={lists} unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }} now={LONG_AGO} />
    </PortsProvider>,
  )
  expect(radio('This month')).toBeChecked()
  // Kept through the browser's shared store, which is what outlives a reload.
  expect(fake.ports.sharedStore.get('history-window')).toBe('month')
})
