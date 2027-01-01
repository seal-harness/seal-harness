import { cleanup, fireEvent, render, screen, within } from '@testing-library/react'
import type { SetupStep } from '../../core/api/setup'
import { VaultStep } from './VaultStep'
import { stubMatchMedia, withPorts } from './testing'

beforeEach(stubMatchMedia)
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

const noop = () => {}

const ready: SetupStep = { id: 'vault', required: true, status: 'ready', code: 'vault_open', detail: 'Key type: `x25519`.', actions: [] }

it('a vault that is already open is not a dead end: it offers the way on', () => {
  // Reachable from the provider page's Back. Before this, the page rendered a
  // Details block and nothing else — no button, and the rail gives a vault row
  // no back-link either.
  const went: string[] = []
  render(<VaultStep rail={[]} step={ready} busy={false} failure={null} onCreate={noop} onReopen={noop}
    onReload={noop} onUseKey={noop} onStartOver={noop} onNext={() => went.push('provider')} />, { wrapper: withPorts })
  fireEvent.click(screen.getByRole('button', { name: 'Continue to providers' }))
  expect(went).toEqual(['provider'])
})

it('a vault that still needs work does not offer the way on', () => {
  const pending: SetupStep = { ...ready, status: 'pending', code: 'no_vault', actions: ['create'] }
  render(<VaultStep rail={[]} step={pending} busy={false} failure={null} onCreate={noop} onReopen={noop}
    onReload={noop} onUseKey={noop} onStartOver={noop} />, { wrapper: withPorts })
  expect(screen.queryByRole('button', { name: 'Continue to providers' })).toBeNull()
  expect(screen.getByRole('button', { name: 'Create vault' })).toBeInTheDocument()
})

// ---------- a broken vault has a way out, not only Check again ----------

const blocked: SetupStep = {
  id: 'vault', required: true, status: 'blocked', code: 'key_file_unreadable',
  detail: 'security.toml names `keys.txt`, which cannot be read.', actions: ['use-key', 'start-over', 'recheck'],
}

it('a missing key offers supplying one by path', () => {
  const used: unknown[] = []
  render(<VaultStep rail={[]} step={blocked} busy={false} failure={null} onCreate={noop} onReopen={noop}
    onReload={noop} onUseKey={(k) => used.push(k)} onStartOver={noop} />, { wrapper: withPorts })
  expect(screen.getByText(/cannot be found/)).toBeInTheDocument()
  const path = screen.getByLabelText('Key file')
  fireEvent.change(path, { target: { value: '/home/me/keys/seal.txt' } })
  fireEvent.click(screen.getByRole('button', { name: 'Use this key' }))
  expect(used).toEqual([{ identity_path: '/home/me/keys/seal.txt' }])
})

it('a missing key offers supplying it by pasted text', () => {
  const used: unknown[] = []
  render(<VaultStep rail={[]} step={blocked} busy={false} failure={null} onCreate={noop} onReopen={noop}
    onReload={noop} onUseKey={(k) => used.push(k)} onStartOver={noop} />, { wrapper: withPorts })
  fireEvent.change(screen.getByLabelText('Or paste its contents'), { target: { value: 'AGE-SECRET-KEY-1ABC' } })
  fireEvent.click(screen.getByRole('button', { name: 'Use this key' }))
  expect(used).toEqual([{ identity_text: 'AGE-SECRET-KEY-1ABC' }])
})

it('starting over is deliberate: it asks once, then creates a local-key vault', () => {
  const started: unknown[] = []
  render(<VaultStep rail={[]} step={blocked} busy={false} failure={null} onCreate={noop} onReopen={noop}
    onReload={noop} onUseKey={noop} onStartOver={(s) => started.push(s)} />, { wrapper: withPorts })
  fireEvent.click(screen.getByRole('button', { name: 'Start this vault over' }))
  expect(started).toEqual([])
  const confirm = screen.getByRole('group', { name: 'Start this vault over' })
  fireEvent.click(within(confirm).getByRole('button', { name: 'Start this vault over' }))
  expect(started).toEqual([{ backend: 'local' }])
})

it('a refused key is marked on its field, not repeated as a general failure', () => {
  render(<VaultStep rail={[]} step={blocked} busy={false}
    failure={{ kind: 'other', code: 'key_check_failed', at: 0, request: 'POST /api/setup/vault/use-key',
      message: 'identity_path: that key does not open the vault on this machine; nothing was changed' }}
    onCreate={noop} onReopen={noop} onReload={noop} onUseKey={noop} onStartOver={noop} />, { wrapper: withPorts })
  expect(screen.getByText(/does not open the vault/)).toBeInTheDocument()
  expect(screen.queryByText('The vault was not created')).toBeNull()
})

it('a mismatched key says so in its own words', () => {
  const mismatch: SetupStep = { ...blocked, code: 'key_no_match', detail: 'The key does not open the vault.' }
  render(<VaultStep rail={[]} step={mismatch} busy={false} failure={null} onCreate={noop} onReopen={noop}
    onReload={noop} onUseKey={noop} onStartOver={noop} />, { wrapper: withPorts })
  expect(screen.getByText('The key and the vault do not match')).toBeInTheDocument()
})
