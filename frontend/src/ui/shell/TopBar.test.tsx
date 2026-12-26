import { fireEvent, render, screen } from '@testing-library/react'
import type { ConnState } from '../../core/connection/socket'
import type { Route } from '../../core/routes'
import { createStore } from '../../core/store'
import type { LiveConnection } from '../../core/stream/live'
import { LiveProvider } from '../bind/live'
import { HealthProvider } from '../health/context'
import { AccessProvider, type ShellAccess } from './access'
import { TopBar } from './TopBar'

function show(route: Route, access: ShellAccess = { open: false, signOut: null }) {
  const live = { state: createStore<ConnState>({ s: 'live' }), catchingUp: createStore(false), onFrame: () => () => {} } as unknown as LiveConnection
  const bar = (r: Route) => (
    <LiveProvider live={live}><HealthProvider store={createStore(null)}><AccessProvider value={access}><TopBar route={r} theme="light" /></AccessProvider></HealthProvider></LiveProvider>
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

it('names the version beside the brand', () => {
  show({ page: 'start' })
  expect(screen.getByText('v0.1.0')).toBeInTheDocument()
})

it('the areas are links: a plain click stays in the app, Ctrl, Cmd or Shift click is left to the browser', () => {
  window.history.replaceState(null, '', '/health')
  show({ page: 'health' })
  for (const name of ['Sessions', 'Files', 'Machines', 'Settings']) {
    const area = screen.getByRole('link', { name })
    for (const init of [{ ctrlKey: true }, { metaKey: true }, { shiftKey: true }]) expect(fireEvent.click(area, init)).toBe(true)
  }
  expect(window.location.pathname).toBe('/health')
  expect(screen.getByRole('link', { name: 'Machines' })).toHaveAttribute('href', '/machines')
  expect(fireEvent.click(screen.getByRole('link', { name: 'Machines' }))).toBe(false)
  expect(window.location.pathname).toBe('/machines')
})
