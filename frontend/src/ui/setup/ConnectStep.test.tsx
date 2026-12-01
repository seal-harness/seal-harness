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

it('the Ollama address hint names the address Seal is set to, not always this machine', () => {
  const noop = () => {}
  const props = { rail: [], onConnect: noop, onTest: noop, onBack: noop, onFinish: noop, onReopen: noop, onToVault: noop }
  const ollama: ProviderCard = { ...cloud(true), id: 'ollama', label: 'Ollama (local)', base_url: 'http://gpu-box:11434' }
  const { rerender } = render(<ConnectStep {...props} card={ollama} state={{ phase: 'idle' }} />, { wrapper: withPorts })
  expect(screen.getByText('Empty: keeps http://gpu-box:11434. Type another address to use Ollama somewhere else.')).toBeVisible()
  expect(screen.getByLabelText('Address (optional)')).toHaveAttribute('placeholder', 'http://gpu-box:11434')
  rerender(<ConnectStep {...props} card={{ ...ollama, base_url: null }} state={{ phase: 'idle' }} />)
  expect(screen.getByText(/Empty: Ollama on this machine \(http:\/\/localhost:11434\)/)).toBeVisible()
})
