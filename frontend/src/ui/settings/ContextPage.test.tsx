import { fireEvent, render, screen, waitFor } from '@testing-library/react'
import type { HttpRequest } from '../../core/ports'
import { createFakePorts } from '../../core/connection/fakePorts'
import { PortsProvider } from '../bind/core'
import { LiveProvider } from '../bind/live'
import { createStore } from '../../core/store'
import type { LiveConnection } from '../../core/stream/live'
import { ContextPage } from './ContextPage'

const body = (warnAtPercent = 80) => ({
  warnAtPercent,
  defaults: { warnAtPercent: 80 },
  bounds: { warnAtPercent: { min: 1, max: 100 } },
})

function mount(answer: (req: HttpRequest) => { status: number; body: unknown } = () => ({ status: 200, body: body() })) {
  const fake = createFakePorts()
  fake.ports.http = (req) => { fake.requests.push(req); return Promise.resolve(answer(req)) }
  // A page that follows live changes needs a connection, and this test is not
  // about refetching: one that never fires a frame is enough.
  const live = { onFrame: () => () => {}, state: createStore({ s: 'live' }) } as unknown as LiveConnection
  render(<LiveProvider live={live}><PortsProvider ports={fake.ports}><ContextPage /></PortsProvider></LiveProvider>)
  return fake
}

it('names the setting, the range and the default, and says the warning is once per session', async () => {
  mount()
  expect(await screen.findByLabelText('Warn at (% of the context window)')).toHaveValue('80')
  expect(screen.getByText("Warn when a session's context is nearly full.")).toBeInTheDocument()
  expect(screen.getByText('From 1 to 100 percent. Default 80 percent.')).toBeInTheDocument()
  expect(screen.getByText(/once per session/)).toBeInTheDocument()
})

it('shows the value in effect, and Reset is disabled when already at the default', async () => {
  mount()
  expect(await screen.findByLabelText(/Warn at/)).toHaveValue('80')
  expect(screen.getByRole('button', { name: 'Reset to default' })).toBeDisabled()
})

it('a value outside the range shows a problem and Save is refused without a request', async () => {
  const fake = mount()
  const field = await screen.findByLabelText(/Warn at/)
  fireEvent.change(field, { target: { value: '101' } })
  expect(await screen.findByText('Warn at is a whole number of percent from 1 to 100.')).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Save changes' })).toBeDisabled()
  expect(fake.requests.map((r) => r.method)).toEqual(['GET'])
})

it('a save sends the number and shows the saved value', async () => {
  let stored = body()
  const fake = mount((req) => {
    if (req.method === 'PUT') {
      stored = body((req.body as { warnAtPercent: number }).warnAtPercent)
      return { status: 200, body: stored }
    }
    return { status: 200, body: stored }
  })
  const field = await screen.findByLabelText(/Warn at/)
  fireEvent.change(field, { target: { value: '60' } })
  fireEvent.click(screen.getByRole('button', { name: 'Save changes' }))
  await waitFor(() => expect(fake.requests.some((r) => r.method === 'PUT')).toBe(true))
  expect(fake.requests.find((r) => r.method === 'PUT')?.body).toEqual({ warnAtPercent: 60 })
  expect(await screen.findByLabelText(/Warn at/)).toHaveValue('60')
})

it('an unreadable settings file says so rather than blaming the threshold', async () => {
  mount((req) => req.method === 'PUT'
    ? { status: 503, body: { error: 'no', code: 'settings_unreadable' } }
    : { status: 200, body: body() })
  const field = await screen.findByLabelText(/Warn at/)
  fireEvent.change(field, { target: { value: '60' } })
  fireEvent.click(screen.getByRole('button', { name: 'Save changes' }))
  expect(await screen.findByText(/Seal can't read its settings file, so nothing was changed\./)).toBeInTheDocument()
})
