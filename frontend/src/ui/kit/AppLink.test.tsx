import { fireEvent, render, screen } from '@testing-library/react'
import { AppLink } from './AppLink'

beforeEach(() => window.history.replaceState(null, '', '/'))

it('is a real link to the route\'s address', () => {
  render(<AppLink to={{ page: 'settings', section: 'agents' }}>Agents</AppLink>)
  expect(screen.getByRole('link', { name: 'Agents' })).toHaveAttribute('href', '/settings/agents')
})

it('handles a plain click in the app: no page load, the address changes', () => {
  render(<AppLink to={{ page: 'session', id: 's 1' }}>Open</AppLink>)
  const handled = !fireEvent.click(screen.getByRole('link', { name: 'Open' }))
  expect(handled).toBe(true)
  expect(window.location.pathname).toBe('/sessions/s%201')
})

it.each([
  ['Ctrl', { ctrlKey: true }],
  ['Cmd', { metaKey: true }],
  ['Shift', { shiftKey: true }],
  ['Alt', { altKey: true }],
  ['middle button', { button: 1 }],
])('leaves a %s click to the browser (a new tab or window)', (_, init) => {
  render(<AppLink to={{ page: 'health' }}>Health</AppLink>)
  const left = fireEvent.click(screen.getByRole('link', { name: 'Health' }), init)
  expect(left).toBe(true)
  expect(window.location.pathname).toBe('/')
})

it('runs its own plain-click step in place of the plain navigation', () => {
  const onNavigate = vi.fn()
  render(<AppLink to={{ page: 'start' }} onNavigate={onNavigate}>New</AppLink>)
  window.history.replaceState(null, '', '/health')
  expect(fireEvent.click(screen.getByRole('link', { name: 'New' }))).toBe(false)
  expect(onNavigate).toHaveBeenCalledTimes(1)
  expect(window.location.pathname).toBe('/health')
  fireEvent.click(screen.getByRole('link', { name: 'New' }), { ctrlKey: true })
  expect(onNavigate).toHaveBeenCalledTimes(1)
})

it('does nothing more when its own click handler already took the click', () => {
  render(<AppLink to={{ page: 'machines' }} onClick={(e) => e.preventDefault()}>Machines</AppLink>)
  fireEvent.click(screen.getByRole('link', { name: 'Machines' }))
  expect(window.location.pathname).toBe('/')
})

/**
 * A link may contain a control — the session rail nests its status control
 * inside a row's end anchor. A click belonging to that control is the
 * control's, not the link's: without this, marking a session navigated to it.
 */
it('leaves a click on a control nested inside it to that control', () => {
  let prevented: boolean | null = null
  render(
    <AppLink to={{ page: 'session', id: 'a' }} onClick={(e) => { prevented = e.defaultPrevented }}>
      Session a
      <button type="button">Session status: a</button>
    </AppLink>,
  )
  fireEvent.click(screen.getByRole('button', { name: 'Session status: a' }))
  // The link did not navigate and did not take the click: it left the browser's
  // own default action (a button is its own activation target) alone.
  expect(window.location.pathname).toBe('/')
  expect(prevented).toBe(false)
})

/** A click on the link's own text, or on anything around the control, still
 * navigates: the exception is the nested control, not the whole end column. */
it('still navigates on a click beside a nested control', () => {
  render(
    <AppLink to={{ page: 'session', id: 'a' }}>
      Session a
      <button type="button">Session status: a</button>
    </AppLink>,
  )
  const link = screen.getByRole('link', { name: /Session a/ })
  // The link element itself, which is where a click on its text lands.
  expect(fireEvent.click(link)).toBe(false)
  expect(window.location.pathname).toBe('/sessions/a')
})

/** The panel a control opens is part of the control's UI, so a click on its
 * padding must not navigate either: it carries the same opt-in marker. */
it('leaves a click on an opted-in nested area (an open panel) to it', () => {
  render(
    <AppLink to={{ page: 'session', id: 'a' }}>
      Session a
      <span role="group" aria-label="Set session status" data-owns-clicks>padding</span>
    </AppLink>,
  )
  fireEvent.click(screen.getByRole('group', { name: 'Set session status' }))
  expect(window.location.pathname).toBe('/')
})

/** Opt-in matters: an unrelated group inside a link is still the link's click, so
 * a future `role="group"` cannot silently cost a link its navigation. */
it('navigates on a click on a nested element that did not opt in', () => {
  render(
    <AppLink to={{ page: 'session', id: 'a' }}>
      Session a
      <span role="group" aria-label="Some unrelated group">text</span>
    </AppLink>,
  )
  fireEvent.click(screen.getByRole('group', { name: 'Some unrelated group' }))
  expect(window.location.pathname).toBe('/sessions/a')
})
