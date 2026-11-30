import { render, screen } from '@testing-library/react'
import type { ConnState } from '../../core/connection/socket'
import type { HealthSummary } from '../../core/health/summary'
import type { ProblemsSummary } from '../../core/problems/summary'
import { createStore } from '../../core/store'
import type { LiveConnection } from '../../core/stream/live'
import { LiveProvider } from '../bind/live'
import { ProblemsProvider } from './context'
import { HealthButton } from './HealthButton'

function show(conn: ConnState, health: HealthSummary | null) {
  const live = { state: createStore(conn), catchingUp: createStore(false), onFrame: () => () => {} } as unknown as LiveConnection
  const stores = { summary: createStore<ProblemsSummary>({ offered: true, count: 0, version: 0, current: true }), health: createStore(health) }
  render(<LiveProvider live={live}><ProblemsProvider stores={stores}><HealthButton /></ProblemsProvider></LiveProvider>)
}

it('shows the server health once known, but Reconnecting always wins', () => {
  show({ s: 'live' }, { overall: 'ok', attention: 0, reasons: [] })
  expect(screen.getByRole('button')).toHaveTextContent('All systems ready')
})

it('keeps the connection state visible while reconnecting', () => {
  show({ s: 'reconnecting', attempt: 1, nextTryAt: 0 }, { overall: 'ok', attention: 0, reasons: [] })
  expect(screen.getByRole('status')).toHaveTextContent('Reconnecting')
  expect(screen.queryByText('All systems ready')).toBeNull()
})

it('before the summary is known it says only that it is connected', () => {
  show({ s: 'live' }, null)
  expect(screen.getByRole('status')).toHaveTextContent('Connected')
})
