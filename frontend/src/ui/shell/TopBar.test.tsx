import { fireEvent, render, screen } from '@testing-library/react'
import type { ConnState } from '../../core/connection/socket'
import type { Route } from '../../core/routes'
import type { HealthSummary } from '../../core/health/summary'
import { createStore } from '../../core/store'
import type { LiveConnection } from '../../core/stream/live'
import { LiveProvider } from '../bind/live'
import { HealthProvider } from '../health/context'
import { AccessProvider, type ShellAccess } from './access'
import { TopBar } from './TopBar'

const READY: HealthSummary = { overall: 'ok', attention: 0, reasons: [] }

function show(route: Route, access: ShellAccess = { open: false, signOut: null }, health: HealthSummary | null = null) {
  const live = { state: createStore<ConnState>({ s: 'live' }), catchingUp: createStore(false), onFrame: () => () => {} } as unknown as LiveConnection
  const bar = (r: Route) => (
    <LiveProvider live={live}><HealthProvider store={createStore(health)}><AccessProvider value={access}><TopBar route={r} theme="light" /></AccessProvider></HealthProvider></LiveProvider>
  )
  const view = render(bar(route))
  return { go: (r: Route) => view.rerender(bar(r)) }
}

it('Sessions leads back to the session that was open before another area', () => {
  const v = show({ page: 'session', id: 's1' })
  v.go({ page: 'files' })
  expect(screen.getByRole('link', { name: 'Sessions' })).toHaveAttribute('href', '/sessions/s1')
  v.go({ page: 'start' })
  v.go({ page: 'machines' })
  expect(screen.getByRole('link', { name: 'Sessions' })).toHaveAttribute('href', '/')
})

it('warns on every page while access control is off, and leads to the Access settings', () => {
  show({ page: 'files' }, { open: true, signOut: null })
  expect(screen.getByRole('link', { name: /^Access control is off/ })).toHaveAttribute('href', '/settings/access')
  expect(screen.queryByRole('button', { name: 'Sign out' })).toBeNull()
})

it('offers Sign out when signed in with a passkey, and says when it did not work', async () => {
  const signOut = vi.fn(async () => ({ ok: false as const, error: { kind: 'failed' as const, status: 500, message: 'no' } }))
  show({ page: 'start' }, { open: false, signOut })
  expect(screen.queryByRole('link', { name: /^Access control is off/ })).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: 'Sign out' }))
  expect(await screen.findByRole('button', { name: 'Sign out failed, try again' })).toBeEnabled()
  expect(signOut).toHaveBeenCalledTimes(1)
})

it('puts the status at the far right, just left of Sign out, and the access warning left of both', () => {
  const signOut = vi.fn(async () => ({ ok: true as const, value: null }))
  show({ page: 'start' }, { open: true, signOut }, READY)
  const bar = document.querySelector('header.topbar')!
  const end = bar.querySelector('.topbar-end')!
  // The pushed group is the last thing in the bar, so everything in it sits at the right edge.
  expect(bar.lastElementChild).toBe(end)
  // Within it: the access warning, then the status, then Sign out, which is last.
  const order = [...end.children].map((el) => el.tagName)
  expect(order).toEqual(['A', 'A', 'BUTTON'])
  expect(end.children[0]).toHaveAccessibleName(/^Access control is off/)
  expect(end.children[1]).toHaveAccessibleName(/^Status: /)
  expect(end.lastElementChild).toHaveTextContent('Sign out')
})

it('names the version beside the brand', () => {
  show({ page: 'start' })
  expect(screen.getByText('v0.1.0')).toBeInTheDocument()
})

it('the areas are links: a plain click stays in the app, Ctrl, Cmd or Shift click is left to the browser', () => {
  window.history.replaceState(null, '', '/status')
  show({ page: 'status' })
  for (const name of ['Sessions', 'Files', 'Machines', 'Settings']) {
    const area = screen.getByRole('link', { name })
    for (const init of [{ ctrlKey: true }, { metaKey: true }, { shiftKey: true }]) expect(fireEvent.click(area, init)).toBe(true)
  }
  expect(window.location.pathname).toBe('/status')
  expect(screen.getByRole('link', { name: 'Machines' })).toHaveAttribute('href', '/machines')
  expect(fireEvent.click(screen.getByRole('link', { name: 'Machines' }))).toBe(false)
  expect(window.location.pathname).toBe('/machines')
})
