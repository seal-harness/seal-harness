import { render, screen } from '@testing-library/react'
import { createFakePorts } from '../../core/connection/fakePorts'
import type { ConnState } from '../../core/connection/socket'
import { createStore } from '../../core/store'
import type { LiveConnection } from '../../core/stream/live'
import { PortsProvider } from '../bind/core'
import { LiveProvider } from '../bind/live'
import { ScheduleRunsPage } from './ScheduleRunsPage'

const NIGHTLY = {
  id: 'n1', name: 'nightly', schedule: '0 3 * * *', timezone: 'Europe/Berlin', prompt: 'p', agent_def_id: null,
  enabled: true, last_fire: null, run_count: 2, consecutive_failures: 1, next_fire: null,
}

function show(runs: { status: number; body: unknown }) {
  const fake = createFakePorts()
  fake.answerHttp((req) => (req.path.endsWith('/runs') ? runs : { status: 200, body: NIGHTLY }))
  const live = { state: createStore<ConnState>({ s: 'live' }), onFrame: () => () => {}, features: createStore(null) } as unknown as LiveConnection
  render(<PortsProvider ports={fake.ports}><LiveProvider live={live}><ScheduleRunsPage id="n1" /></LiveProvider></PortsProvider>)
}

it('a failed load says so and offers to try again; it never looks like no runs', async () => {
  show({ status: 500, body: { error: 'boom' } })
  expect(await screen.findByRole('alert')).toHaveTextContent('Could not load the runs')
  expect(screen.getByRole('button', { name: 'Try again' })).toBeEnabled()
  expect(screen.queryByText(/No runs yet/)).toBeNull()
  expect(screen.queryByText(/^\d+ runs?$/)).toBeNull()
})

it('a failed run says Failed and nothing more', async () => {
  show({ status: 200, body: { runs: [
    { startedAt: '2026-12-01T02:00:00Z', endedAt: '2026-12-01T02:00:05Z', status: 'failed', sessionId: 's2', manual: false },
    { startedAt: '2026-11-30T02:00:00Z', endedAt: '2026-11-30T02:01:48Z', status: 'completed', sessionId: 's1', manual: false },
  ] } })
  const rows = await screen.findAllByRole('row')
  expect(rows[1]).toHaveTextContent(/Failed5 sOpen session$/)
  expect(rows[2]).toHaveTextContent(/Finished1 min 48 sOpen session$/)
  expect(screen.getByText('The last run failed')).toBeVisible()
})
