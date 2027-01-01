import { act, fireEvent, render, screen } from '@testing-library/react'
import type { ConnState } from '../../core/connection/socket'
import { createFakePorts } from '../../core/connection/fakePorts'
import { createRecorder } from '../../core/recording/recorder'
import { createScreenshot } from '../../core/capture/screenshot'
import { fakeScreenshotDevice } from '../../core/capture/testing'
import { fakeRecordingDevice } from '../../core/recording/testing'
import type { Route } from '../../core/routes'
import { createStore } from '../../core/store'
import type { LiveConnection } from '../../core/stream/live'
import { PortsProvider } from '../bind/core'
import { LiveProvider } from '../bind/live'
import { HealthProvider } from '../health/context'
import { InjectedRecorderProvider } from '../recording/context'
import { AccessProvider, type ShellAccess } from './access'
import { TopBar } from './TopBar'


function show(route: Route, access: ShellAccess = { open: false, signOut: null }, opts: { support?: 'ok' | 'insecure' | 'unsupported'; address?: string } = {}) {
  const live = { state: createStore<ConnState>({ s: 'live' }), catchingUp: createStore(false), onFrame: () => () => {} } as unknown as LiveConnection
  const recDevice = fakeRecordingDevice(opts)
  const fake = createFakePorts()
  const recorder = createRecorder(recDevice, { clock: fake.ports.clock, save: () => {} })
  const fakeShot = createScreenshot(fakeScreenshotDevice(opts), { save: () => {} })
  // TopBar reads `ports` for the one version read a report makes, so tests give it a fake.
  const bar = (r: Route) => (
    <PortsProvider ports={fake.ports}>
      <InjectedRecorderProvider recorder={recorder} screenshot={fakeShot} address={opts.address ?? 'https://seal.test'}>
        <LiveProvider live={live}><HealthProvider store={createStore(null)}><AccessProvider value={access}><TopBar route={r} theme="light" /></AccessProvider></HealthProvider></LiveProvider>
      </InjectedRecorderProvider>
    </PortsProvider>
  )
  const view = render(bar(route))
  return {
    go: (r: Route) => view.rerender(bar(r)),
    recorder,
    recDevice,
    fake,
    /** Press a bug-menu item the way the menu does: the action then the machine. */
    /** Press a bug-menu item through the real menu: it sets the last action, then starts. */
    pick: (choice: 'record' | 'screenshot') => {
      const item = choice === 'record' ? 'Record a video' : 'Screenshot a region'
      fireEvent.click(screen.getByRole('button', { name: 'Report a bug' }))
      fireEvent.click(screen.getByRole('button', { name: item }))
    },
  }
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

it('offers the bug icon, immediately left of Sign out', () => {
  show({ page: 'start' }, { open: false, signOut: async () => ({ ok: true, value: null }) as const })
  expect(screen.getByRole('button', { name: 'Report a bug' })).toBeInTheDocument()
  const out = screen.getByRole('button', { name: 'Sign out' })
  // DOM order, not pixels: the bug control's wrapper is the element just before Sign out.
  const wrapper = document.querySelector('.bug-menu')!
  expect(wrapper.parentElement).toBe(out.parentElement)
  expect(wrapper.nextElementSibling).toBe(out)
})

it('offers the bug icon with protection off, when Sign out is not there', () => {
  show({ page: 'start' }, { open: true, signOut: null })
  expect(screen.getByRole('button', { name: 'Report a bug' })).toBeInTheDocument()
  expect(screen.queryByRole('button', { name: 'Sign out' })).toBeNull()
})

it('says why the recording cannot work here, in a band beside the header, naming the action', async () => {
  const v = show({ page: 'start' }, { open: false, signOut: null }, { support: 'insecure', address: 'http://192.168.1.20:8080' })
  v.pick('record')
  await act(async () => { await Promise.resolve() })
  const band = await screen.findByText(/Recording needs https:\/\/ or localhost/)
  expect(band.getAttribute('role')).toBe('status')
})

it('says a screenshot cannot be taken here, in its own words', async () => {
  const v = show({ page: 'start' }, { open: false, signOut: null }, { support: 'insecure', address: 'http://192.168.1.20:8080' })
  v.pick('screenshot')
  await act(async () => { await Promise.resolve() })
  const band = await screen.findByText(/Screenshot needs https:\/\/ or localhost/)
  expect(band.getAttribute('role')).toBe('status')
})

it('opens the report dialog when a capture is ready, reads the version once on open, and returns focus to the bug icon on close', async () => {
  const v = show({ page: 'start' }, { open: false, signOut: null })
  const f = { page: '/sessions/abc', at: 0, browser: 't', window: { width: 800, height: 600, dpr: 1, screenWidth: 800, screenHeight: 600 } }
  await act(async () => { await v.recorder.start(f) })
  await act(async () => { await v.recorder.stop() })
  await act(async () => { await Promise.resolve() })
  expect(screen.getByRole('heading', { name: 'Bug report' })).toBeInTheDocument()
  const versions = v.fake.requests.filter((r) => r.path === '/api/version')
  expect(versions).toHaveLength(1)
  fireEvent.click(screen.getByRole('button', { name: 'Discard' }))
  expect(screen.queryByRole('heading', { name: 'Bug report' })).toBeNull()
  expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Report a bug' }))
})

it('shows the frozen-frame overlay when a screenshot freezes, crosshair layer and all', async () => {
  const v = show({ page: 'start' }, { open: false, signOut: null })
  v.pick('screenshot')
  await act(async () => { await Promise.resolve() })
  expect(screen.getByRole('dialog', { name: /Drag a rectangle/ })).toBeInTheDocument()
})

it('a recording that captured no bytes opens the dialog in its empty state', async () => {
  const v = show({ page: 'start' }, { open: false, signOut: null })
  v.recDevice.yields(null)
  const f = { page: '/sessions/abc', at: 0, browser: 't', window: { width: 800, height: 600, dpr: 1, screenWidth: 800, screenHeight: 600 } }
  await act(async () => { await v.recorder.start(f) })
  await act(async () => { await v.recorder.stop() })
  await act(async () => { await Promise.resolve() })
  expect(screen.getByText('Nothing was captured.')).toBeInTheDocument()
  expect(screen.queryByRole('button', { name: 'Save' })).toBeNull()
  expect(screen.queryByRole('button', { name: 'Copy report' })).toBeNull()
})

it('a cancelled region select returns focus to the bug icon', async () => {
  const v = show({ page: 'start' }, { open: false, signOut: null })
  v.pick('screenshot')
  await act(async () => { await Promise.resolve() })
  expect(screen.getByRole('dialog', { name: /Drag a rectangle/ })).toBeInTheDocument()
  fireEvent.keyDown(window, { key: 'Escape' })
  await act(async () => { await Promise.resolve() })
  expect(screen.queryByRole('dialog', { name: /Drag a rectangle/ })).toBeNull()
  expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Report a bug' }))
})
