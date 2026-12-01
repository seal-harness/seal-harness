import { act, fireEvent, render, screen } from '@testing-library/react'
import { createFakePorts } from '../../core/connection/fakePorts'
import { createStore } from '../../core/store'
import type { LiveConnection } from '../../core/stream/live'
import { PortsProvider } from '../bind/core'
import { LiveProvider } from '../bind/live'
import { RunNowButton } from './useRunNow'

function show(features: string[] | null) {
  const fake = createFakePorts()
  const offered = createStore<readonly string[] | null>(features)
  const live = { features: offered, onFrame: () => () => {} } as unknown as LiveConnection
  render(<PortsProvider ports={fake.ports}><LiveProvider live={live}><RunNowButton scheduleId="n1" /></LiveProvider></PortsProvider>)
  return { ...fake, offered }
}

it('shows Run now only once the server says it can run a schedule on demand', () => {
  const t = show(null)
  expect(screen.queryByRole('button', { name: 'Run now' })).toBeNull()
  act(() => t.offered.set(['seq']))
  expect(screen.queryByRole('button', { name: 'Run now' })).toBeNull()
  act(() => t.offered.set(['seq', 'schedule-run']))
  expect(screen.getByRole('button', { name: 'Run now' })).toBeEnabled()
})

it('shows a refusal as a refusal, and asks again only when clicked again', async () => {
  const t = show(['schedule-run'])
  t.answerHttp(() => ({ status: 409, body: { error: 'x', code: 'run_in_progress' } }))
  fireEvent.click(screen.getByRole('button', { name: 'Run now' }))
  expect(await screen.findByRole('status')).toHaveTextContent('A run is already in progress.')
  expect(t.requests).toHaveLength(1)
})
