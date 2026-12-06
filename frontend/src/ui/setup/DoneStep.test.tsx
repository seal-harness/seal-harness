import { fireEvent, render, screen, within } from '@testing-library/react'
import type { Repo } from '../../core/api/repos'
import type { ProviderCard, SetupState } from '../../core/api/setup'
import type { Resource } from '../../core/resources/resource'
import type { ConnectState } from '../../core/setup/flow'
import { DoneStep } from './DoneStep'
import { stubMatchMedia, withPorts } from './testing'

beforeEach(stubMatchMedia)
afterEach(() => vi.unstubAllGlobals())

const ollama = (default_model: string | null): ProviderCard => ({
  id: 'ollama', label: 'ollama', configured: true, isDefault: true, default_model,
  requires_base_url: false, requires_name: false, readiness: 'ready', readiness_models: 1,
})

const data: SetupState = {
  required_complete: true,
  steps: [
    { id: 'vault', required: true, status: 'ready', code: 'vault_open', detail: 'Key type: `x25519`.', actions: [] },
    // The gateway's provider line names the model it falls back to, whether the provider has it or not.
    { id: 'provider', required: true, status: 'ready', code: 'provider_ready', detail: 'ollama · llama3.2', actions: [] },
  ],
  providers: [],
}

const noop = () => {}

function show(card: ProviderCard, connect: ConnectState = { phase: 'connected', saved: true, models: 1, verified: true, latencyMs: 212, modelNames: [] }, more: { onFixProvider?: () => void; onFixRepo?: () => void; repos?: Resource<Repo[]> } = {}) {
  render(<DoneStep rail={[]} data={data} isProtected card={card} connect={connect} repos={more.repos ?? { phase: 'ready', data: [] }}
    onSend={async () => null} onOpen={noop}
    onCheckAgain={noop} onFixVault={noop} onFixProvider={more.onFixProvider ?? noop} onFixRepo={more.onFixRepo ?? noop} />, { wrapper: withPorts })
  return within(screen.getByRole('list', { name: 'Setup check' }))
}

it('names no model the provider was not asked about, and says none is chosen', () => {
  const check = show(ollama(null))
  expect(screen.getByRole('list', { name: 'Setup check' })).not.toHaveTextContent('llama3.2')
  const row = check.getByText('Model').closest('li')!
  expect(row).toHaveTextContent('None chosen')
  expect(row).not.toHaveTextContent('Ready')
})

it('names the model chosen for new sessions', () => {
  const check = show(ollama('fake:latest'))
  const row = check.getByText('Model').closest('li')!
  expect(row).toHaveTextContent('fake:latest is used for new sessions')
})

it('a provider that did not answer fails its check, says so, and offers to fix it', () => {
  const fixed: string[] = []
  const check = show(ollama('fake:latest'), { phase: 'test-failed', saved: true, cause: 'provider-unreachable', at: 0 }, { onFixProvider: () => fixed.push('provider') })
  expect(screen.getByRole('heading', { level: 1 })).toHaveTextContent('Seal Harness is almost ready')
  // Five rows now: Access, Vault, Provider, Model and the optional Repository.
  // The denominator is the row count, as the requirement words it.
  expect(screen.getByText('3 of 5 checks passed')).toBeVisible()
  const row = check.getByText('Provider').closest('li')!
  expect(row).toHaveTextContent('Ollama (local) did not answer')
  expect(row).toHaveTextContent('Needs attention')
  fireEvent.click(within(row).getByRole('button', { name: 'Fix this' }))
  expect(fixed).toEqual(['provider'])
  expect(screen.getByRole('button', { name: 'Check again' })).toBeVisible()
})

it('a throttled test is not a failed check and never says the key works', () => {
  const check = show(ollama('fake:latest'), { phase: 'test-failed', saved: true, cause: 'provider-rate-limited', at: 0 })
  expect(screen.getByRole('heading', { level: 1 })).toHaveTextContent('Seal Harness is ready')
  const row = check.getByText('Provider').closest('li')!
  expect(row).toHaveTextContent('not tested')
  expect(row).not.toHaveTextContent(/works|passed/)
})

it('a provider Seal never asked is saved, not checked, and never shown as tested', () => {
  const check = show(ollama('fake:latest'), { phase: 'connected', saved: true, models: 1, verified: false, latencyMs: null, modelNames: [] })
  const row = check.getByText('Provider').closest('li')!
  expect(row).toHaveTextContent('saved, not checked')
  expect(row).not.toHaveTextContent(/passed|tested|answered/)
})

it('a provider Seal asked shows how long it took to answer', () => {
  const check = show(ollama('fake:latest'))
  expect(check.getByText('Provider').closest('li')!).toHaveTextContent('answered in 212 ms with 1 model')
})
