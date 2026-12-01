import { render, screen } from '@testing-library/react'
import type { ProviderCard } from '../../core/api/setup'
import { ConnectStep } from './ConnectStep'
import { stubMatchMedia, withPorts } from './testing'

beforeEach(stubMatchMedia)
afterEach(() => vi.unstubAllGlobals())

const cloud = (configured: boolean): ProviderCard => ({
  id: 'ollama-cloud', label: 'Ollama Cloud', configured, isDefault: true, default_model: null,
  requires_base_url: false, requires_name: false, readiness: null, readiness_models: null,
})

it('a rejected key keeps the key field, though saving it made the provider configured', () => {
  const noop = () => {}
  const props = { rail: [], onConnect: noop, onTest: noop, onBack: noop, onFinish: noop, onReopen: noop, onToVault: noop }
  const { rerender } = render(<ConnectStep {...props} card={cloud(false)} state={{ phase: 'idle' }} />, { wrapper: withPorts })
  rerender(<ConnectStep {...props} card={cloud(true)} state={{ phase: 'test-failed', saved: true, cause: 'provider-key-rejected', at: 0 }} />)
  expect(screen.getByLabelText('API key')).toHaveAttribute('aria-invalid', 'true')
  expect(screen.getByText('Ollama Cloud did not accept this key. Paste it again here.')).toBeVisible()
  expect(screen.getByRole('button', { name: 'Save and test again' })).toBeDisabled()
})
