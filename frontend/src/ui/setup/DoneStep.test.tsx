import { cleanup, fireEvent, render, screen, within } from '@testing-library/react'
import type { Repo } from '../../core/api/repos'
import type { ProviderCard, SetupState } from '../../core/api/setup'
import type { Resource } from '../../core/resources/resource'
import type { ConnectState } from '../../core/setup/flow'
import { DoneStep } from './DoneStep'
import { stubMatchMedia, withPorts } from './testing'

beforeEach(stubMatchMedia)
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

const ollama = (default_model: string | null): ProviderCard => ({
  id: 'ollama', label: 'ollama', configured: true, isDefault: true, default_model,
  requires_base_url: false, requires_name: false, readiness: 'ready', readiness_models: 1,
})

const data: SetupState = {
  required_complete: true,
  machine_count: 0, reached_machines: 0, machines_unreadable: false,
  local_execution_recorded: false, allow_localhost: true, hardened_build: false,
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
    onCheckAgain={noop} onFixVault={noop} onFixProvider={more.onFixProvider ?? noop} onFixRepo={more.onFixRepo ?? noop} onFixMachines={noop} />, { wrapper: withPorts })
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
  // Six rows now: Access, Vault, Provider, Model, the optional Repository and
  // the optional Machines. The count names the list the person is reading (the
  // operator decision, 2026-12-17): it counts rows, not steps.
  expect(screen.getByText('3 of 6 checks passed')).toBeVisible()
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

// ── The optional repository row ────────────────────────────────────────────

const connected: ConnectState = { phase: 'connected', saved: true, models: 1, verified: true, latencyMs: 1, modelNames: [] }

it('D2: a registered repository says Set up', () => {
  const check = show(ollama('fake:latest'), connected,
    { repos: { phase: 'ready', data: [{ id: 'tools', url: 'https://github.com/acme/tools.git', vcsKind: 'github', signIn: 'pat', vaultKey: 'github-pat', username: null, publicKey: null }] } })
  expect(check.getByText('Repository').closest('li')).toHaveTextContent('Set up.')
})

it('D3: a skipped repository renders no marker, no pill, and never "Needs a look"', () => {
  const check = show(ollama('fake:latest'), connected, { repos: { phase: 'ready', data: [] } })
  const row = check.getByText('Repository').closest('li')!
  expect(row).toHaveTextContent('None yet')
  expect(row).not.toHaveTextContent('Needs a look')
  expect(row.querySelector('.pill')).toBeNull()
  expect(row.querySelector('[role="img"]')).toBeNull()
})

it('D4: a failed repository read is not "None yet"', () => {
  const check = show(ollama('fake:latest'), { phase: 'connected', saved: true, models: 1, verified: true, latencyMs: 1, modelNames: [] },
    { repos: { phase: 'failed', error: { kind: 'failed', message: '500' } } })
  const row = check.getByText('Repository').closest('li')!
  expect(row).toHaveTextContent('could not be read')
  expect(row).not.toHaveTextContent('None yet')
})

it('D5a: a skipped optional step does not block "All steps passed"', () => {
  show(ollama('fake:latest'), connected, { repos: { phase: 'ready', data: [] } })
  expect(screen.getByRole('heading', { level: 1 })).toHaveTextContent('Seal Harness is ready')
})

it('D5b: a failed repository read does not read as finished', () => {
  const check = show(ollama('fake:latest'), connected, { repos: { phase: 'failed', error: { kind: 'failed', message: '500' } } })
  expect(screen.getByRole('heading', { level: 1 })).toHaveTextContent('Seal Harness is almost ready')
  expect(check.getByText('Repository').closest('li')).toHaveTextContent('Needs attention')
})

it('D6: the heading no longer says four, so a sixth step needs no copy edit', () => {
  show(ollama('fake:latest'), connected, { repos: { phase: 'ready', data: [] } })
  const eyebrow = screen.getByRole('heading', { level: 1 }).previousElementSibling!
  expect(eyebrow).toHaveTextContent('All steps passed')
  expect(eyebrow).not.toHaveTextContent('four')
})

it('D7: the optional Machines row states the local-execution position in every state', () => {
  const show = (over: Partial<SetupState>) => {
    render(<DoneStep rail={[]} data={{ ...data, ...over }} isProtected card={ollama('m')}
      connect={{ phase: 'connected', saved: true, models: 1, verified: true, latencyMs: 5, modelNames: [] }}
      repos={{ phase: 'ready', data: [] }} onSend={async () => null} onOpen={noop} onCheckAgain={noop}
      onFixVault={noop} onFixProvider={noop} onFixRepo={noop} onFixMachines={noop} />, { wrapper: withPorts })
    return screen.getByText('Machines').closest('li')!
  }
  // none + not recorded
  let row = show({})
  expect(row).toHaveTextContent('None yet')
  expect(row).toHaveTextContent('Local execution is still allowed')
  cleanup()
  // one machine + recorded, local off
  row = show({ machine_count: 1, local_execution_recorded: true, allow_localhost: false })
  expect(row).toHaveTextContent('1 machine set up.')
  expect(row).toHaveTextContent('Commands run only on the machines you add.')
  cleanup()
  // two machines + recorded, local on
  row = show({ machine_count: 2, local_execution_recorded: true, allow_localhost: true })
  expect(row).toHaveTextContent('2 machines set up.')
  expect(row).toHaveTextContent('Commands may run on this machine and the machines you add.')
  cleanup()
  // unreadable list is a warning, NEVER a failure: an optional step must not
  // make a finished setup read as incomplete.
  row = show({ machines_unreadable: true })
  expect(row).toHaveTextContent('could not be read')
  expect(row).not.toHaveTextContent('Needs attention')
})

it('D8: an unreadable machine list does not make the heading read almost ready', () => {
  render(<DoneStep rail={[]} data={{ ...data, machines_unreadable: true }} isProtected card={ollama('m')}
    connect={{ phase: 'connected', saved: true, models: 1, verified: true, latencyMs: 5, modelNames: [] }}
    repos={{ phase: 'ready', data: [] }} onSend={async () => null} onOpen={noop} onCheckAgain={noop}
    onFixVault={noop} onFixProvider={noop} onFixRepo={noop} onFixMachines={noop} />, { wrapper: withPorts })
  expect(screen.getByRole('heading', { level: 1 })).not.toHaveTextContent('almost ready')
})

it('D9: the Machines row has a Fix this back to the machine step', () => {
  let fixed = 0
  render(<DoneStep rail={[]} data={data} isProtected card={ollama('m')}
    connect={{ phase: 'connected', saved: true, models: 1, verified: true, latencyMs: 5, modelNames: [] }}
    repos={{ phase: 'ready', data: [] }} onSend={async () => null} onOpen={noop} onCheckAgain={noop}
    onFixVault={noop} onFixProvider={noop} onFixRepo={noop} onFixMachines={() => { fixed++ }} />, { wrapper: withPorts })
  const row = screen.getByText('Machines').closest('li')!
  fireEvent.click(row.querySelector('button')!)
  expect(fixed).toBe(1)
})
