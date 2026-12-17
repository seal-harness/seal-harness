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

it('shows the server status once known, but Reconnecting always wins', () => {
  show({ s: 'live' }, { overall: 'ok', attention: 0, reasons: [] })
  expect(screen.getByRole('link', { name: 'Status: All systems ready' })).toBeInTheDocument()
})

it('is one icon with the words in its label and tooltip, so the bar stays narrow', () => {
  show({ s: 'live' }, { overall: 'attention', attention: 1, reasons: ['vault_locked'] })
  const link = screen.getByRole('link', { name: 'Status: Vault is locked' })
  // The words are the link's label and tooltip; nothing wider is drawn in the bar.
  expect(link).toHaveAttribute('title', 'Vault is locked')
  expect(link).toHaveTextContent('')
  expect(link.querySelector('svg')).not.toBeNull()
})

it('keeps the connection state visible while reconnecting', () => {
  show({ s: 'reconnecting', attempt: 1, nextTryAt: 0 }, { overall: 'ok', attention: 0, reasons: [] })
  expect(screen.getByRole('status')).toHaveTextContent('Reconnecting')
  expect(screen.queryByRole('link', { name: /^Status: / })).toBeNull()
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
  expect(screen.getByRole('link', { name: 'Status: Vault is locked' })).toBeInTheDocument()
  act(() => health.set({ overall: 'ok', attention: 0, reasons: [] }))
  expect(screen.getByRole('link', { name: 'Status: All systems ready' })).toBeInTheDocument()
  expect(screen.queryByTitle('Vault is locked')).toBeNull()
  act(() => conn.set({ s: 'reconnecting', attempt: 1, nextTryAt: 0 }))
  expect(screen.getByRole('status')).toHaveTextContent('Reconnecting')
  expect(screen.queryByRole('link', { name: /^Status: / })).toBeNull()
})

it('once known, the status is a link to the status page', () => {
  window.history.replaceState(null, '', '/')
  show({ s: 'live' }, { overall: 'ok', attention: 0, reasons: [] })
  const status = screen.getByRole('link', { name: 'Status: All systems ready' })
  expect(status).toHaveAttribute('href', '/status')
  expect(fireEvent.click(status, { ctrlKey: true })).toBe(true)
  expect(window.location.pathname).toBe('/')
  expect(fireEvent.click(status)).toBe(false)
  expect(window.location.pathname).toBe('/status')
})
