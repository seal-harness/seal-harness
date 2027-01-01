import { fireEvent, render, screen } from '@testing-library/react'
import type { ConnState } from '../../core/connection/socket'
import { createFakePorts } from '../../core/connection/fakePorts'
import { createRecorder } from '../../core/recording/recorder'
import { fakeRecordingDevice } from '../../core/recording/testing'
import type { Route } from '../../core/routes'
import { createStore } from '../../core/store'
import type { LiveConnection } from '../../core/stream/live'
import { LiveProvider } from '../bind/live'
import { HealthProvider } from '../health/context'
import { InjectedRecorderProvider } from '../recording/context'
import { AccessProvider, type ShellAccess } from './access'
import { TopBar } from './TopBar'

function make(opts: { support?: 'ok' | 'insecure' | 'unsupported' } = {}) {
  const fake = createFakePorts()
  const recorder = createRecorder(fakeRecordingDevice(opts), { clock: fake.ports.clock, save: () => {} })
  return { recorder, fake }
}

function show(route: Route, access: ShellAccess = { open: false, signOut: null }, opts: { support?: 'ok' | 'insecure' | 'unsupported'; address?: string } = {}) {
  const live = { state: createStore<ConnState>({ s: 'live' }), catchingUp: createStore(false), onFrame: () => () => {} } as unknown as LiveConnection
  const { recorder } = make(opts)
  const bar = (r: Route) => (
    <InjectedRecorderProvider recorder={recorder} address={opts.address ?? 'https://seal.test'}>
      <LiveProvider live={live}><HealthProvider store={createStore(null)}><AccessProvider value={access}><TopBar route={r} theme="light" /></AccessProvider></HealthProvider></LiveProvider>
    </InjectedRecorderProvider>
  )
  const view = render(bar(route))
  return { go: (r: Route) => view.rerender(bar(r)), recorder }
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

it('offers Record a video, immediately left of Sign out', () => {
  show({ page: 'start' }, { open: false, signOut: async () => ({ ok: true as const, value: null }) })
  const record = screen.getByRole('button', { name: 'Record a video' })
  // DOM order, not pixels: the recorder is the element just before Sign out.
  expect(record.nextElementSibling).toBe(screen.getByRole('button', { name: 'Sign out' }))
})

it('offers Record a video with protection off, when Sign out is not there', () => {
  show({ page: 'files' }, { open: true, signOut: null })
  expect(screen.getByRole('button', { name: 'Record a video' })).toBeInTheDocument()
  expect(screen.queryByRole('button', { name: 'Sign out' })).toBeNull()
})

it('says why it cannot record here, in a band beside the header rather than in it', async () => {
  const v = show({ page: 'start' }, { open: false, signOut: null }, { support: 'insecure', address: 'http://192.168.1.20:8080' })
  await v.recorder.start({ page: '/', at: 0, browser: 't', window: { width: 800, height: 600, dpr: 1, screenWidth: 800, screenHeight: 600 } })
  // The connection status is a role=status too; this is the note band.
  const band = await screen.findByText(/Recording needs https:\/\/ or localhost/)
  expect(band.getAttribute('role')).toBe('status')
  // A sibling of the header, not a child: the wide bar is 52px with no wrap, so a
  // full-width row inside it would clip and push the status items off the edge.
  expect(band.closest('header')).toBeNull()
  expect(band.previousElementSibling?.tagName).toBe('HEADER')
  expect(band).toHaveTextContent('Recording needs https:// or localhost. This page is at http://192.168.1.20:8080.')
})
