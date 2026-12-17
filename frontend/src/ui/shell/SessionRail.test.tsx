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
/** The row wrapper: after the split the count and tab badge live in srow-end,
 * a SIBLING of srow-main, so they are not within row(). */
const rowBox = (id: string) => document.querySelector<HTMLElement>(`[data-session-id="${id}"]`)!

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
  expect(within(rowBox('a')).getByLabelText('3 new replies')).toHaveTextContent('3')
  // Read sessions show no number.
  expect(within(rowBox('b')).queryByLabelText(/new repl/)).toBeNull()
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
  expect(within(rowBox('a')).getByRole('img', { name: 'Tab a' })).toHaveAttribute('title', 'Tab a. From Telegram or Signal: /a <message>')
  expect(within(rowBox('c')).queryByRole('img', { name: /^Tab / })).toBeNull()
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

it('Active tabs comes first: what waits for you or finished unseen above what is still working; the rest is Recent', () => {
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
  expect(headings).toEqual(['Active tabs', 'Recent'])
  expect(headings).not.toContain('Working')
  const order = within(nav).getAllByRole('link', { name: /session \w+ / }).map((a) => /session (\w+) /.exec(a.textContent ?? '')?.[1])
  expect(order).toEqual(['n', 'u', 'r', 'w', 'old'])
  expect(within(row('n')).getByRole('img', { name: 'Needs you' })).toBeInTheDocument()
  expect(within(row('u')).getByRole('img', { name: 'Idle, unread' })).toBeInTheDocument()
  expect(within(row('w')).getByRole('img', { name: 'Working' })).toBeInTheDocument()
  expect(within(rowBox('w')).getByRole('img', { name: 'Tab 0' })).toBeInTheDocument()
})

it('a row is a link to its session; Ctrl or Cmd click opens it the browser\'s way, a plain click in the app', () => {
  window.history.replaceState(null, '', '/')
  show()
  // The row is a wrapper with two anchors to the same place; the title anchors
  // (srow-main) and the end (srow-end) both navigate. Only the wrapper has no
  // href.
  const main = screen.getAllByRole('link', { name: /session a / })[0]!
  expect(main).toHaveClass('srow-main')
  expect(main).toHaveAttribute('href', '/sessions/a')
  expect(fireEvent.click(main, { ctrlKey: true })).toBe(true)
  expect(fireEvent.click(main, { metaKey: true })).toBe(true)
  expect(window.location.pathname).toBe('/')
  expect(fireEvent.click(main)).toBe(false)
  expect(window.location.pathname).toBe('/sessions/a')
  // The end anchor navigates the same way (Done-when 8 names both ends).
  window.history.replaceState(null, '', '/')
  const end = rowBox('a').querySelector<HTMLAnchorElement>('a.srow-end')!
  expect(end).toHaveAttribute('href', '/sessions/a')
  expect(fireEvent.click(end, { metaKey: true })).toBe(true)
  expect(window.location.pathname).toBe('/')
  const add = screen.getByRole('link', { name: 'New session' })
  expect(add).toHaveAttribute('href', '/')
  expect(fireEvent.click(add, { ctrlKey: true })).toBe(true)
})

// --- U8: the mark control, the On hold section, and what a failure says ------

const withMarks = (rows: SessionInfo[], extra: Partial<Lists> = {}): Lists =>
  ({ tabSessions: [], recentSessions: rows, archivedSessions: [], workingSessionIds: [], needsYouSessionIds: [], ...extra })

const m = (id: string, mark: SessionInfo['mark']): SessionInfo => s(id, { mark })

function showLists(l: Lists) {
  const fake = createFakePorts()
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail lists={l} unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }} now={0} />
    </PortsProvider>,
  )
  return fake
}

it('the rail shows Active tabs, On hold, Harnesses and Recent in that order', () => {
  const tab = (index: number, sessionId: string) =>
    ({ index, kind: 'harness', label: 'hx', status: 'running', sessionId, edited: false, stale: false, origin: null, attachCommand: null })
  const l: Lists = {
    tabSessions: [m('a', 'active')],
    recentSessions: [m('h', 'on_hold'), m('r', 'done')],
    archivedSessions: [],
    workingSessionIds: [], needsYouSessionIds: [],
    // The harness runs a DIFFERENT session, so it does not suppress the
    // Active-tabs row under test.
    tabs: [tab(2, 'hz')],
  }
  showLists(l)
  const nav = screen.getByRole('navigation', { name: 'Sessions' })
  // A collapsible heading's first child is its chevron, so read the spans.
  const headings = Array.from(nav.querySelectorAll('.rail-group')).map((h) =>
    Array.from(h.querySelectorAll('span'))[0]?.textContent)
  expect(headings).toEqual(['Active tabs', 'On hold', 'Harnesses', 'Recent'])
})

it('Active tabs and On hold rows carry the control; Recent rows do not', () => {
  showLists(withMarks([m('h', 'on_hold'), m('r', 'done')], { tabSessions: [m('a', 'active')] }))
  expect(screen.getAllByRole('button', { name: /Session status:/ })).toHaveLength(2)
  expect(within(rowBox('a')).getByRole('button', { name: /Session status:/ })).toBeInTheDocument()
  expect(within(rowBox('h')).getByRole('button', { name: /Session status:/ })).toBeInTheDocument()
  expect(within(rowBox('r')).queryByRole('button', { name: /Session status:/ })).toBeNull()
})

it('an On hold row offers Done and Abandoned only: it is already On hold', () => {
  showLists(withMarks([m('h', 'on_hold')]))
  const control = within(rowBox('h')).getByRole('button', { name: /Session status:/ })
  fireEvent.focus(control)
  const panel = screen.getByRole('group', { name: 'Set session status' })
  expect(Array.from(panel.querySelectorAll('button')).map((b) => b.textContent)).toEqual(['Done', 'Abandoned'])
})

it('choosing Done on an On hold row calls the route once and moves it to Recent before any answer', async () => {
  const fake = createFakePorts()
  const calls: string[] = []
  fake.ports.http = async (req) => {
    calls.push(`${req.method} ${req.path}`)
    return new Promise(() => {})
  }
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail lists={withMarks([m('a', 'active'), m('h', 'on_hold')], { tabSessions: [m('a', 'active')] })} unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }} now={0} />
    </PortsProvider>,
  )
  const control = within(rowBox('h')).getByRole('button', { name: /Session status:/ })
  fireEvent.focus(control)
  fireEvent.click(screen.getByRole('button', { name: 'Done' }))
  expect(calls).toEqual(['PUT /api/sessions/h/mark'])
  // The row has left On hold for Recent before Seal answered.
  const head = Array.from(document.querySelectorAll<HTMLElement>('.rail-group'))
    .find((h) => h.textContent?.startsWith('Recent'))
  expect(head).toBeTruthy()
  // Focus followed it to the moved row.
  expect(document.activeElement).toBe(document.querySelector('[data-session-id="h"] .srow-main'))
  await Promise.resolve()
})

it('a refused mark on an On hold row returns it to On hold and says what went wrong', async () => {
  const fake = createFakePorts()
  fake.ports.http = async () => ({ status: 404, body: { error: 'session not found' } })
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail lists={withMarks([m('h', 'on_hold')])} unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }} now={0} />
    </PortsProvider>,
  )
  const control = within(rowBox('h')).getByRole('button', { name: /Session status:/ })
  fireEvent.focus(control)
  fireEvent.click(screen.getByRole('button', { name: 'Abandoned' }))
  const notice = await screen.findByRole('status')
  expect(notice).toHaveTextContent(/Could not set Abandoned/)
  expect(within(rowBox('h')).queryByText('Done')).toBeNull()
  expect(within(rowBox('h')).queryByText('Abandoned')).toBeNull()
})

it('the On hold section shows its count, starts expanded, and collapses and re-opens', () => {
  showLists(withMarks([m('h1', 'on_hold'), m('h2', 'on_hold')]))
  const head = Array.from(document.querySelectorAll<HTMLElement>('.rail-group'))
    .find((h) => h.textContent?.startsWith('On hold'))!
  expect(head.textContent).toContain('2')
  expect(head).toHaveAttribute('aria-expanded', 'true')
  expect(rowBox('h1')).toBeInTheDocument()
  fireEvent.click(head)
  expect(head).toHaveAttribute('aria-expanded', 'false')
  // Collapsing does not lose the rows: they come back on re-open.
  expect(document.querySelector('[data-session-id="h1"]')).toBeNull()
  fireEvent.click(head)
  expect(head).toHaveAttribute('aria-expanded', 'true')
  expect(rowBox('h1')).toBeInTheDocument()
})

it('an On-hold-only rail is not "No sessions yet"', () => {
  showLists(withMarks([m('h', 'on_hold')]))
  expect(screen.queryByText(/No sessions yet/)).toBeNull()
  expect(rowBox('h')).toBeInTheDocument()
})

it('the genuinely empty rail still says "No sessions yet"', () => {
  showLists(withMarks([]))
  expect(screen.getByText(/No sessions yet/)).toBeInTheDocument()
})

it('the mark is in the row accessible name in Recent, so a finished session is not read as merely idle', () => {
  showLists(withMarks([m('d', 'done'), m('x', 'abandoned')]))
  expect(within(rowBox('d')).getByText('Done')).toBeInTheDocument()
  expect(within(rowBox('x')).getByText('Abandoned')).toBeInTheDocument()
  const pill = within(rowBox('d')).getByText('Done')
  // Not aria-hidden: hiding it would leave screen-reader users hearing "Idle".
  expect(pill.closest('[aria-hidden="true"]')).toBeNull()
})

it('harness rows carry no mark pill (the operator dropped it)', () => {
  const tab = (index: number, sessionId: string) =>
    ({ index, kind: 'harness', label: 'hx', status: 'running', sessionId, edited: false, stale: false, origin: null, attachCommand: null })
  const l: Lists = {
    tabSessions: [], recentSessions: [m('d', 'done')], archivedSessions: [],
    workingSessionIds: [], needsYouSessionIds: [], tabs: [tab(2, 'd')],
  }
  showLists(l)
  // The session row is filed in Recent with its label; the harness row has none.
  const harnessHead = Array.from(document.querySelectorAll<HTMLElement>('.rail-group'))
    .find((h) => h.textContent?.includes('Harnesses'))!
  // The harness row is the link right after its heading.
  const harnessRow = harnessHead.nextElementSibling as HTMLElement
  expect(harnessRow.className).toContain('srow')
  expect(within(harnessRow).queryByText('Done')).toBeNull()
})

it('choosing Done calls the route once and moves the row to Recent before any answer', async () => {
  const fake = createFakePorts()
  const calls: string[] = []
  fake.ports.http = async (req) => {
    calls.push(`${req.method} ${req.path}`)
    // Never answers: the row must move optimistically.
    return new Promise(() => {})
  }
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail lists={withMarks([m('a', 'active')], { tabSessions: [m('a', 'active')] })} unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }} now={0} />
    </PortsProvider>,
  )
  const control = within(rowBox('a')).getByRole('button', { name: /Session status:/ })
  fireEvent.focus(control)
  fireEvent.click(screen.getByRole('button', { name: 'Done' }))
  // No answer yet, and the row has already left Active tabs.
  expect(calls).toEqual(['PUT /api/sessions/a/mark'])
  const head = Array.from(document.querySelectorAll<HTMLElement>('.rail-group'))
    .find((h) => h.textContent?.startsWith('Recent'))
  expect(head).toBeTruthy()
  await Promise.resolve()
})

it('a refused change returns the row and says what went wrong, with no retry button', async () => {
  const fake = createFakePorts()
  fake.ports.http = async () => ({ status: 404, body: { error: 'session not found' } })
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail lists={withMarks([m('a', 'active')], { tabSessions: [m('a', 'active')] })} unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }} now={0} />
    </PortsProvider>,
  )
  const control = within(rowBox('a')).getByRole('button', { name: /Session status:/ })
  fireEvent.focus(control)
  fireEvent.click(screen.getByRole('button', { name: 'Done' }))
  // The reason appears outside the scroller; retrying is choosing again.
  const notice = await screen.findByRole('status')
  expect(notice).toHaveTextContent(/Could not set Done/)
  expect(within(notice).queryByRole('button')).toBeNull()
  // The row is back in Active tabs.
  const head = Array.from(document.querySelectorAll<HTMLElement>('.rail-group'))
    .find((h) => h.textContent?.startsWith('Active tabs'))!
  expect(head).toBeTruthy()
})

it('there is no notice on success', async () => {
  const fake = createFakePorts()
  fake.ports.http = async () => ({ status: 200, body: { ok: true } })
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail lists={withMarks([m('a', 'active')], { tabSessions: [m('a', 'active')] })} unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }} now={0} />
    </PortsProvider>,
  )
  fireEvent.focus(within(rowBox('a')).getByRole('button', { name: /Session status:/ }))
  fireEvent.click(screen.getByRole('button', { name: 'Done' }))
  await Promise.resolve()
  expect(screen.queryByRole('status')).toBeNull()
})

it('marking the session whose page is open navigates nowhere', () => {
  window.history.replaceState(null, '', '/sessions/a')
  const fake = createFakePorts()
  fake.ports.http = async () => ({ status: 200, body: { ok: true } })
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail activeId="a" lists={withMarks([m('a', 'active')], { tabSessions: [m('a', 'active')] })} unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }} now={0} />
    </PortsProvider>,
  )
  fireEvent.focus(within(rowBox('a')).getByRole('button', { name: /Session status:/ }))
  fireEvent.click(screen.getByRole('button', { name: 'Done' }))
  expect(window.location.pathname).toBe('/sessions/a')
})

// --- the reported bug: marking another session must not move the page -------

/**
 * Looking at one session's page while marking ANOTHER Done used to jump the
 * page to the marked session. Choosing a mark changes the row, never which
 * session the person is looking at.
 */
it('marking a session that is not the open one leaves the page where it was', () => {
  window.history.replaceState(null, '', '/sessions/b')
  const fake = createFakePorts()
  fake.ports.http = async () => ({ status: 200, body: { ok: true } })
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail
        activeId="b"
        lists={withMarks([m('a', 'active'), m('b', 'active')], { tabSessions: [m('a', 'active'), m('b', 'active')] })}
        unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }}
        now={0}
      />
    </PortsProvider>,
  )
  const control = within(rowBox('a')).getByRole('button', { name: /Session status:/ })
  fireEvent.focus(control)
  fireEvent.click(screen.getByRole('button', { name: 'Done' }))
  expect(window.location.pathname).toBe('/sessions/b')
})

/** Abandoned moves a row out of Active tabs too, so it gets the same assertion. */
it('marking another session Abandoned leaves the page where it was', () => {
  window.history.replaceState(null, '', '/sessions/b')
  const fake = createFakePorts()
  fake.ports.http = async () => ({ status: 200, body: { ok: true } })
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail
        activeId="b"
        lists={withMarks([m('a', 'active'), m('b', 'active')], { tabSessions: [m('a', 'active'), m('b', 'active')] })}
        unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }}
        now={0}
      />
    </PortsProvider>,
  )
  const control = within(rowBox('a')).getByRole('button', { name: /Session status:/ })
  fireEvent.focus(control)
  fireEvent.click(screen.getByRole('button', { name: 'Abandoned' }))
  expect(window.location.pathname).toBe('/sessions/b')
})

/** Opening the status menu is not visiting the session: a click on the chevron
 * of ANOTHER row must not navigate either. */
it('opening the status menu of another session leaves the page where it was', () => {
  window.history.replaceState(null, '', '/sessions/b')
  const fake = createFakePorts()
  fake.ports.http = async () => ({ status: 200, body: { ok: true } })
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail
        activeId="b"
        lists={withMarks([m('a', 'active'), m('b', 'active')], { tabSessions: [m('a', 'active'), m('b', 'active')] })}
        unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }}
        now={0}
      />
    </PortsProvider>,
  )
  fireEvent.click(within(rowBox('a')).getByRole('button', { name: /Session status:/ }))
  expect(window.location.pathname).toBe('/sessions/b')
  expect(screen.getByRole('group', { name: 'Set session status' })).toBeInTheDocument()
})

/** The panel's own padding is inside the row's anchor too, so a click there must
 * not navigate either (it is 4 px of visible panel, not a dead zone). */
it('a click inside the open menu panel does not navigate', () => {
  window.history.replaceState(null, '', '/sessions/b')
  const fake = createFakePorts()
  fake.ports.http = async () => ({ status: 200, body: { ok: true } })
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail
        activeId="b"
        lists={withMarks([m('a', 'active'), m('b', 'active')], { tabSessions: [m('a', 'active'), m('b', 'active')] })}
        unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }}
        now={0}
      />
    </PortsProvider>,
  )
  fireEvent.focus(within(rowBox('a')).getByRole('button', { name: /Session status:/ }))
  fireEvent.click(screen.getByRole('group', { name: 'Set session status' }))
  expect(window.location.pathname).toBe('/sessions/b')
})

/**
 * Marking another session leaves the page alone, and focus still has somewhere
 * to go. The control unmounts with the row, so focus MUST be placed or it falls
 * to `document.body` (design §6.2) — that is why it lands on the moved row, and
 * landing there is not the reported distraction: the page is still the one the
 * person was reading.
 */
it('marking another session keeps the page, and focus still lands somewhere', () => {
  window.history.replaceState(null, '', '/sessions/b')
  const fake = createFakePorts()
  fake.ports.http = async () => ({ status: 200, body: { ok: true } })
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail
        activeId="b"
        lists={withMarks([m('a', 'active'), m('b', 'active')], { tabSessions: [m('a', 'active'), m('b', 'active')] })}
        unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }}
        now={0}
      />
    </PortsProvider>,
  )
  const control = within(rowBox('a')).getByRole('button', { name: /Session status:/ })
  fireEvent.focus(control)
  fireEvent.click(screen.getByRole('button', { name: 'Done' }))
  // The page the person was reading is untouched.
  expect(window.location.pathname).toBe('/sessions/b')
  // Focus is on the moved row rather than dropped on the document.
  expect(document.activeElement).toBe(document.querySelector('[data-session-id="a"] .srow-main'))
  expect(document.activeElement).not.toBe(document.body)
})

/** Marks on the session whose page is open still move focus to its row: that
 * session's control unmounted, and the row is the feedback (design §6.2). */
it('marking the open session still moves focus to its row', () => {
  window.history.replaceState(null, '', '/sessions/a')
  const fake = createFakePorts()
  fake.ports.http = async () => ({ status: 200, body: { ok: true } })
  render(
    <PortsProvider ports={fake.ports}>
      <SessionRail
        activeId="a"
        lists={withMarks([m('a', 'active')], { tabSessions: [m('a', 'active')] })}
        unread={{ get: () => 0, subscribe: () => () => {}, isUnread: () => false }}
        now={0}
      />
    </PortsProvider>,
  )
  fireEvent.focus(within(rowBox('a')).getByRole('button', { name: /Session status:/ }))
  fireEvent.click(screen.getByRole('button', { name: 'Done' }))
  expect(document.activeElement).toBe(document.querySelector('[data-session-id="a"] .srow-main'))
})
