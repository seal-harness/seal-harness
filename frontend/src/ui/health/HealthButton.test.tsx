import { act, fireEvent, render, screen } from '@testing-library/react'
import type { ConnState } from '../../core/connection/socket'
import type { HealthSummary } from '../../core/health/summary'
import { createStore } from '../../core/store'
import type { LiveConnection } from '../../core/stream/live'
import { LiveProvider } from '../bind/live'
import { HealthProvider } from './context'
import { HealthButton } from './HealthButton'

function show(conn: ConnState, health: HealthSummary | null) {
  const live = { state: createStore(conn), catchingUp: createStore(false), onFrame: () => () => {} } as unknown as LiveConnection
  render(<LiveProvider live={live}><HealthProvider store={createStore(health)}><HealthButton /></HealthProvider></LiveProvider>)
}

it('shows the server health once known, but Reconnecting always wins', () => {
  show({ s: 'live' }, { overall: 'ok', attention: 0, reasons: [] })
  expect(screen.getByRole('link')).toHaveTextContent('All systems ready')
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

it('"Vault is locked" goes as soon as the server says the vault is open, and "All systems ready" as soon as the connection drops', () => {
  const conn = createStore<ConnState>({ s: 'live' })
  const health = createStore<HealthSummary | null>({ overall: 'attention', attention: 1, reasons: ['vault_locked'] })
  const live = { state: conn, catchingUp: createStore(false), onFrame: () => () => {} } as unknown as LiveConnection
  render(<LiveProvider live={live}><HealthProvider store={health}><HealthButton /></HealthProvider></LiveProvider>)
  expect(screen.getByRole('link')).toHaveTextContent('Vault is locked')
  act(() => health.set({ overall: 'ok', attention: 0, reasons: [] }))
  expect(screen.getByRole('link')).toHaveTextContent('All systems ready')
  expect(screen.queryByText('Vault is locked')).toBeNull()
  act(() => conn.set({ s: 'reconnecting', attempt: 1, nextTryAt: 0 }))
  expect(screen.getByRole('status')).toHaveTextContent('Reconnecting')
  expect(screen.queryByText('All systems ready')).toBeNull()
})

it('once known, the health is a link to the health page', () => {
  window.history.replaceState(null, '', '/')
  show({ s: 'live' }, { overall: 'ok', attention: 0, reasons: [] })
  const health = screen.getByRole('link', { name: 'System health: All systems ready' })
  expect(health).toHaveAttribute('href', '/health')
  expect(fireEvent.click(health, { ctrlKey: true })).toBe(true)
  expect(window.location.pathname).toBe('/')
  expect(fireEvent.click(health)).toBe(false)
  expect(window.location.pathname).toBe('/health')
})
