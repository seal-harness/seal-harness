import { render, screen, within } from '@testing-library/react'
import type { ProviderCard, SetupState } from '../../core/api/setup'
import { DoneStep } from './DoneStep'
import { stubMatchMedia } from './testing'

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

function show(card: ProviderCard) {
  render(<DoneStep rail={[]} data={data} isProtected card={card} connect={{ phase: 'connected', saved: true, models: 1 }} onSend={async () => null} onOpen={() => {}} />)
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
