import { fireEvent, render, screen } from '@testing-library/react'
import type { SetupStep } from '../../core/api/setup'
import { VaultStep } from './VaultStep'
import { stubMatchMedia, withPorts } from './testing'

beforeEach(stubMatchMedia)
afterEach(() => vi.unstubAllGlobals())

const noop = () => {}

const ready: SetupStep = { id: 'vault', required: true, status: 'ready', code: 'vault_open', detail: 'Key type: `x25519`.', actions: [] }

it('a vault that is already open is not a dead end: it offers the way on', () => {
  // Reachable from the provider page's Back. Before this, the page rendered a
  // Details block and nothing else — no button, and the rail gives a vault row
  // no back-link either.
  const went: string[] = []
  render(<VaultStep rail={[]} step={ready} busy={false} failure={null} onCreate={noop} onReopen={noop}
    onReload={noop} onNext={() => went.push('provider')} />, { wrapper: withPorts })
  fireEvent.click(screen.getByRole('button', { name: 'Continue to providers' }))
  expect(went).toEqual(['provider'])
})

it('a vault that still needs work does not offer the way on', () => {
  const pending: SetupStep = { ...ready, status: 'pending', code: 'no_vault', actions: ['create'] }
  render(<VaultStep rail={[]} step={pending} busy={false} failure={null} onCreate={noop} onReopen={noop} onReload={noop} />, { wrapper: withPorts })
  expect(screen.queryByRole('button', { name: 'Continue to providers' })).toBeNull()
  expect(screen.getByRole('button', { name: 'Create vault' })).toBeInTheDocument()
})
