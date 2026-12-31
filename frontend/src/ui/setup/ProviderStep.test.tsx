import { cleanup, fireEvent, render, screen } from '@testing-library/react'
import type { ProviderCard } from '../../core/api/setup'
import type { ConnectState } from '../../core/setup/flow'
import { ProviderStep } from './ProviderStep'
import { stubMatchMedia, withPorts } from './testing'

beforeEach(stubMatchMedia)
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

const cloud = (configured: boolean): ProviderCard => ({
  id: 'ollama-cloud', label: 'Ollama Cloud', configured, isDefault: true, default_model: null,
  requires_base_url: false, requires_name: false, readiness: null, readiness_models: null,
})

const noop = () => {}

const props = () => ({
  rail: [], providers: [cloud(false)], loading: false, skipFailure: null, vaultReady: true,
  onSelect: noop, onConnect: noop, onTest: noop, onFinish: noop, onBack: noop, onReopen: noop,
  onToVault: noop, onCheckAgain: noop, onOtherAddress: noop, onSkip: noop,
})

it('a rejected key keeps the key field, though saving it made the provider configured', () => {
  const { rerender } = render(<ProviderStep {...props()} selected="ollama-cloud" state={{ phase: 'idle' }} />, { wrapper: withPorts })
  rerender(<ProviderStep {...props()} selected="ollama-cloud" state={{ phase: 'test-failed', saved: true, cause: 'provider-key-rejected', at: 0 }} />)
  expect(screen.getByLabelText('API key')).toHaveAttribute('aria-invalid', 'true')
  expect(screen.getByText('Ollama Cloud did not accept this key. Paste it again here.')).toBeVisible()
  expect(screen.getByRole('button', { name: 'Save and test again' })).toBeDisabled()
})

it('the Ollama address hint names the address Seal is set to, not always this machine', () => {
  const ollama: ProviderCard = { ...cloud(true), id: 'ollama', label: 'Ollama (local)', base_url: 'http://gpu-box:11434' }
  const { rerender } = render(<ProviderStep {...props()} providers={[ollama]} selected="ollama" state={{ phase: 'idle' }} />, { wrapper: withPorts })
  expect(screen.getByText('Empty: keeps http://gpu-box:11434. Type another address to use Ollama somewhere else.')).toBeVisible()
  expect(screen.getByLabelText('Address (optional)')).toHaveAttribute('placeholder', 'http://gpu-box:11434')
  rerender(<ProviderStep {...props()} providers={[{ ...ollama, base_url: null }]} selected="ollama" state={{ phase: 'idle' }} />)
  expect(screen.getByText(/Empty: Ollama on this machine \(http:\/\/localhost:11434\)/)).toBeVisible()
})

// ---------- first paint, before anything is chosen ----------

it('with nothing chosen there are no fields and one disabled primary', () => {
  render(<ProviderStep {...props()} selected={null} state={{ phase: 'idle' }} />, { wrapper: withPorts })
  expect(screen.queryByLabelText('API key')).toBeNull()
  expect(screen.queryByLabelText('Address (optional)')).toBeNull()
  expect(screen.getByRole('button', { name: 'Save and test' })).toBeDisabled()
  expect(screen.getByText('Pick a provider to start.')).toBeVisible()
})

it('the provider list is always visible: it is a radiogroup, not something behind a button', () => {
  const six = [cloud(false), { ...cloud(false), id: 'anthropic', label: 'Anthropic' }, { ...cloud(false), id: 'openai', label: 'OpenAI' }]
  render(<ProviderStep {...props()} providers={six} selected="ollama-cloud" state={{ phase: 'idle' }} />, { wrapper: withPorts })
  expect(screen.getByRole('radiogroup', { name: 'Model provider' })).toBeInTheDocument()
  expect(screen.getAllByRole('radio')).toHaveLength(3)
  expect(screen.queryByRole('button', { name: /Change/ })).toBeNull()
})

// ---------- a typed key cannot follow a provider change ----------

it('changing provider clears a typed key, so it is never sent under another provider', () => {
  const anthropic: ProviderCard = { ...cloud(false), id: 'anthropic', label: 'Anthropic' }
  const openrouter: ProviderCard = { ...cloud(false), id: 'openrouter', label: 'OpenRouter' }
  // The caller keys the page by the provider's id; this mirrors SetupGate.
  const page = (id: string) => (
    <ProviderStep {...props()} key={id} providers={[anthropic, openrouter]} selected={id} state={{ phase: 'idle' }} />
  )
  const { rerender } = render(page('anthropic'), { wrapper: withPorts })
  fireEvent.change(screen.getByLabelText('API key'), { target: { value: 'sk-ant-secret' } })
  expect(screen.getByLabelText('API key')).toHaveValue('sk-ant-secret')
  rerender(page('openrouter'))
  expect(screen.getByLabelText('API key')).toHaveValue('')
})

// ---------- the vault-closed recoveries ----------

it('a locked vault offers to reopen it; a missing one offers to go back to step 2', () => {
  const locked: ConnectState = { phase: 'failed', saved: false, stage: 'save', error: { kind: 'refused', message: 'm', code: 'vault_locked' }, at: 0 }
  const missing: ConnectState = { phase: 'failed', saved: false, stage: 'save', error: { kind: 'refused', message: 'm', code: 'vault_not_open', state: 'missing' }, at: 0 }
  const { container, rerender } = render(<ProviderStep {...props()} selected="ollama-cloud" state={locked} />, { wrapper: withPorts })
  /** The foot's own primary, not the one ConnectResult's card also offers. */
  const foot = () => [...container.querySelectorAll('.onb-foot button')].map((b) => b.textContent)
  expect(foot()).toContain('Reopen the vault')
  // ConnectResult's own card offers "Go back to step 2" as well; both call the
  // same action, so what matters is that the foot's primary is one of them.
  rerender(<ProviderStep {...props()} selected="ollama-cloud" state={missing} />)
  expect(foot()).toContain('Go back to step 2')
})

// ---------- Continue is the merged page's exit ----------

it('a passing test offers Continue, which is what reaches the next step', () => {
  const finished: string[] = []
  render(<ProviderStep {...props()} onFinish={() => finished.push('finish')} selected="ollama-cloud"
    state={{ phase: 'connected', saved: true, models: 2, verified: true, latencyMs: 5, modelNames: [] }} />, { wrapper: withPorts })
  fireEvent.click(screen.getByRole('button', { name: 'Continue' }))
  expect(finished).toEqual(['finish'])
  // It does not say "Finish setup": the wizard still has optional steps.
  expect(screen.queryByRole('button', { name: /Finish setup/ })).toBeNull()
})

// ---------- Back leads somewhere ----------

it('Back is offered only when the vault page has a control to show', () => {
  const { rerender } = render(<ProviderStep {...props()} vaultReady selected="ollama-cloud" state={{ phase: 'idle' }} />, { wrapper: withPorts })
  expect(screen.getByRole('button', { name: 'Back' })).toBeInTheDocument()
  rerender(<ProviderStep {...props()} vaultReady={false} selected="ollama-cloud" state={{ phase: 'idle' }} />)
  expect(screen.queryByRole('button', { name: 'Back' })).toBeNull()
})

// ---------- Use Ollama on another machine now focuses the field here ----------

it('“Use Ollama on another machine” reaches the address field on this page', () => {
  const ollama: ProviderCard = { ...cloud(false), id: 'ollama', label: 'Ollama (local)', readiness: 'not-running' }
  let focused = false
  render(<ProviderStep {...props()} providers={[ollama]} selected="ollama" state={{ phase: 'idle' }}
    onOtherAddress={() => { focused = document.activeElement?.id === 'connect-address' }} />, { wrapper: withPorts })
  const field = screen.getByLabelText('Address (optional)')
  field.focus()
  fireEvent.click(screen.getByRole('button', { name: 'Use Ollama on another machine' }))
  expect(focused).toBe(true)
})

// ---------- the blocked-Ollama escape is still a way out ----------

it('a blocked Ollama can still be left knowingly, and the primary is disabled', () => {
  const ollama: ProviderCard = { ...cloud(false), id: 'ollama', label: 'Ollama (local)', readiness: 'not-running' }
  render(<ProviderStep {...props()} providers={[ollama]} selected="ollama" state={{ phase: 'idle' }} />, { wrapper: withPorts })
  expect(screen.getByRole('button', { name: 'Use Ollama (local) and test' })).toBeDisabled()
  expect(screen.getByRole('button', { name: 'Continue without a working provider' })).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Use Ollama on another machine' })).toBeInTheDocument()
})
