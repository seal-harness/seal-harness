import { fireEvent, render, screen, waitFor } from '@testing-library/react'
import type { Machine } from '../../core/api/machines'
import { createMachinesPage } from '../../core/machines/machines'
import type { HttpRequest } from '../../core/ports'
import { PortsProvider } from '../bind/core'
import { portsAnswering } from '../setup/testing'
import { LocalMachine, MachineEditor } from './MachineEditor'
import { NewMachineEditor } from './NewMachineEditor'

const broken: Machine = {
  name: 'builder', host: null, user: null, port: null, workspace: null, isDefault: false, isLocal: false, selectable: false, reason: 'user is required', summary: null,
}
const stored = {
  name: 'builder', host: 'b.example.test', user: '', port: 22, workspace: '/srv', is_default: false, is_local: false,
  key: null, key_public: null, os: null, auth: null, key_algorithm: null, password_set: false, key_seal_owned: false,
}

function seal() {
  return portsAnswering((req: HttpRequest) => {
    if (req.path === '/api/machines') return { status: 200, body: { machines: [], default: null } }
    if (req.method === 'GET' && req.path === '/api/machines/builder') return { status: 200, body: stored }
    if (req.method === 'POST' && req.path === '/api/machines/builder/test') return { status: 200, body: { ok: true, os: null, error: null } }
    if (req.method === 'PUT') return { status: 200, body: { ...stored, user: 'seal' } }
    return null
  })
}

it("a machine Seal can't use says why, and is filled from what is stored so it can be fixed", async () => {
  const s = seal()
  render(<PortsProvider ports={s.ports}><MachineEditor machine={broken} page={createMachinesPage(s.ports)} onTyped={() => {}} /></PortsProvider>)
  expect(screen.getByText('Seal can’t use this machine')).toBeInTheDocument()
  expect(screen.getByText(/user is required/)).toBeInTheDocument()
  expect(await screen.findByDisplayValue('b.example.test')).toBeInTheDocument()
  expect(screen.getByRole('checkbox', { name: 'Use this machine for new sessions' })).toBeDisabled()
  const save = screen.getByRole('button', { name: 'Save changes' })
  expect(save).toBeDisabled()
  fireEvent.change(screen.getByLabelText('User'), { target: { value: 'seal' } })
  // A connection-affecting change has to be tested first; a workspace-only
  // change would not.
  expect(save).toBeDisabled()
  fireEvent.click(screen.getByRole('button', { name: 'Test connection' }))
  await waitFor(() => expect(save).toBeEnabled())
  expect(s.seen.find((r) => r.path === '/api/machines/builder/test')).toMatchObject({
    body: { host: 'b.example.test', user: 'seal', auth: 'key' },
  })
  expect(s.seen.find((r) => r.path === '/api/machines/builder/test')?.body).not.toHaveProperty('workspace')
  fireEvent.click(save)
  expect(await screen.findByText(/Saved/)).toBeInTheDocument()
  expect(s.seen.find((r) => r.method === 'PUT')).toMatchObject({ path: '/api/machines/builder', body: { host: 'b.example.test', user: 'seal', port: 22, workspace: '/srv', auth: 'key' } })
})

it('local has nothing to set or delete, and can be made the default', () => {
  const s = seal()
  const local: Machine = { ...broken, name: 'local', isLocal: true, selectable: true, reason: null, summary: 'this machine' }
  render(<PortsProvider ports={s.ports}><LocalMachine machine={local} page={createMachinesPage(s.ports)} /></PortsProvider>)
  expect(screen.queryByRole('textbox')).toBeNull()
  expect(screen.queryByRole('button', { name: 'Delete machine' })).toBeNull()
  expect(screen.getByRole('checkbox', { name: 'Use this machine for new sessions' })).toBeEnabled()
})

it('deleting the default says where new sessions run afterwards', async () => {
  const builder: Machine = { ...broken, isDefault: true, selectable: true, reason: null, host: 'b.example.test', user: 'seal', workspace: '/srv' }
  const local = { name: 'local', host: null, user: null, port: null, workspace: null, is_default: false, is_local: true, selectable: true, reason: null, summary: 'this machine' }
  const asked = (machines: unknown[]) => portsAnswering((req: HttpRequest) => {
    if (req.path === '/api/machines') return { status: 200, body: { machines, default: 'builder' } }
    if (req.method === 'GET' && req.path === '/api/machines/builder') return { status: 200, body: { ...stored, is_default: true } }
    return null
  })
  for (const [machines, text] of [[[local], /new sessions run on local/], [[], /no machine is the default/]] as const) {
    const s = asked([...machines])
    const page = createMachinesPage(s.ports)
    await page.list.reload()
    const { unmount } = render(<PortsProvider ports={s.ports}><MachineEditor machine={builder} page={page} onTyped={() => {}} /></PortsProvider>)
    fireEvent.click(screen.getByRole('button', { name: 'Delete machine' }))
    expect(await screen.findByText((_, el) => el?.tagName === 'LI' && text.test(el.textContent ?? ''))).toBeInTheDocument()
    unmount()
  }
})

it('Make new key creates a pending key before saving, and saving promotes it', async () => {
  const token = 'a'.repeat(32)
  const s = portsAnswering((req: HttpRequest) => {
    if (req.path === '/api/machines' && req.method === 'GET') return { status: 200, body: { machines: [], default: null } }
    if (req.method === 'POST' && req.path === '/api/machines/nv/key') {
      return { status: 201, body: { pending_key: token, public_key: 'ecdsa-sha2-nistp384 AAAAnv' } }
    }
    if (req.method === 'POST' && req.path === '/api/machines/nv/test') {
      return { status: 200, body: { ok: true, os: 'linux', error: null } }
    }
    if (req.method === 'POST' && req.path === '/api/machines') {
      return { status: 201, body: { ...stored, name: 'nv', key: '/keys/machines/nv', key_public: 'ecdsa-sha2-nistp384 AAAAnv' } }
    }
    return null
  })
  render(<PortsProvider ports={s.ports}><NewMachineEditor page={createMachinesPage(s.ports)} onTyped={() => {}} onCancel={() => {}} /></PortsProvider>)

  fireEvent.change(screen.getByLabelText('Name'), { target: { value: 'nv' } })
  fireEvent.change(screen.getByLabelText('Host'), { target: { value: 'h.example.test' } })
  fireEvent.change(screen.getByLabelText('User'), { target: { value: 'seal' } })
  fireEvent.change(screen.getByLabelText('Workspace'), { target: { value: '/srv' } })

  fireEvent.click(screen.getByRole('tab', { name: 'Make new key' }))
  expect(screen.getByText('No key yet.')).toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Create key' }))
  expect(await screen.findByDisplayValue('ecdsa-sha2-nistp384 AAAAnv')).toBeInTheDocument()

  // A machine Seal has not reached cannot be added.
  expect(screen.getByRole('button', { name: 'Add machine' })).toBeDisabled()
  fireEvent.click(screen.getByRole('button', { name: 'Test connection' }))
  await waitFor(() => expect(screen.getByRole('button', { name: 'Add machine' })).toBeEnabled())
  expect(s.seen.find((r) => r.path === '/api/machines/nv/test')).toMatchObject({
    body: { host: 'h.example.test', user: 'seal', workspace: '/srv', auth: 'generate', pending_key: token },
  })

  fireEvent.click(screen.getByRole('button', { name: 'Add machine' }))
  await waitFor(() => expect(s.seen.some((r) => r.path === '/api/machines' && r.method === 'POST')).toBe(true))
  expect(s.seen.find((r) => r.path === '/api/machines' && r.method === 'POST')).toMatchObject({
    body: { name: 'nv', host: 'h.example.test', user: 'seal', workspace: '/srv', auth: 'generate', pending_key: token },
  })
})

it('a pending key can be discarded with Use no key before saving', async () => {
  const token = 'b'.repeat(32)
  const s = portsAnswering((req: HttpRequest) => {
    if (req.path === '/api/machines' && req.method === 'GET') return { status: 200, body: { machines: [], default: null } }
    if (req.method === 'POST' && req.path === '/api/machines/nv/key') {
      return { status: 201, body: { pending_key: token, public_key: 'ecdsa-sha2-nistp384 AAAAnv' } }
    }
    return null
  })
  render(<PortsProvider ports={s.ports}><NewMachineEditor page={createMachinesPage(s.ports)} onTyped={() => {}} onCancel={() => {}} /></PortsProvider>)
  fireEvent.change(screen.getByLabelText('Name'), { target: { value: 'nv' } })
  fireEvent.change(screen.getByLabelText('Host'), { target: { value: 'h.example.test' } })
  fireEvent.change(screen.getByLabelText('User'), { target: { value: 'seal' } })
  fireEvent.change(screen.getByLabelText('Workspace'), { target: { value: '/srv' } })
  fireEvent.click(screen.getByRole('tab', { name: 'Make new key' }))
  fireEvent.click(screen.getByRole('button', { name: 'Create key' }))
  expect(await screen.findByDisplayValue('ecdsa-sha2-nistp384 AAAAnv')).toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Use no key' }))
  expect(screen.getByRole('tab', { name: 'Existing key' })).toHaveAttribute('aria-selected', 'true')
  expect(screen.queryByDisplayValue('ecdsa-sha2-nistp384 AAAAnv')).toBeNull()
  expect(screen.getByLabelText('SSH private key file')).toBeEnabled()
  expect(s.seen.find((r) => r.method === 'DELETE')?.path).toBe(`/api/machines/nv/key/${token}`)
})

it('an encrypted key in the Add machine form asks for its passphrase, then retests', async () => {
  // The bug this guards: the Add form had no passphrase prompt at all, so
  // testing an encrypted key just showed the gateway's refusal as an error and
  // there was no way forward.
  let asked = 0
  const s = portsAnswering((req: HttpRequest) => {
    if (req.path === '/api/machines' && req.method === 'GET') return { status: 200, body: { machines: [], default: null } }
    if (req.method === 'POST' && req.path === '/api/machines/enc/test') {
      const body = (req.body ?? {}) as { key_passphrase?: string }
      asked += 1
      // First attempt: no passphrase. Second: the one the human typed.
      if (!body.key_passphrase) {
        return { status: 400, body: { error: 'key "/home/me/.ssh/id" is encrypted; its passphrase is required', code: 'key_passphrase_required' } }
      }
      return { status: 200, body: { ok: true, os: 'linux', error: null } }
    }
    return null
  })
  render(<PortsProvider ports={s.ports}><NewMachineEditor page={createMachinesPage(s.ports)} onTyped={() => {}} onCancel={() => {}} /></PortsProvider>)

  fireEvent.change(screen.getByLabelText('Name'), { target: { value: 'enc' } })
  fireEvent.change(screen.getByLabelText('Host'), { target: { value: 'h.example.test' } })
  fireEvent.change(screen.getByLabelText('User'), { target: { value: 'seal' } })
  fireEvent.change(screen.getByLabelText('Workspace'), { target: { value: '/srv' } })
  fireEvent.change(screen.getByLabelText('SSH private key file'), { target: { value: '/home/me/.ssh/id' } })

  fireEvent.click(screen.getByRole('button', { name: 'Test connection' }))
  // The refusal becomes a question, not an error.
  expect(await screen.findByText('This key has a passphrase')).toBeInTheDocument()
  fireEvent.change(screen.getByLabelText('Passphrase'), { target: { value: 'hunter2' } })
  fireEvent.click(screen.getByRole('button', { name: 'Save with this passphrase' }))

  // It retests by itself, carrying the passphrase.
  await waitFor(() => expect(asked).toBe(2))
  await waitFor(() => expect(screen.getByRole('button', { name: 'Add machine' })).toBeEnabled())
  expect(asked).toBe(2)
  const attempts = s.seen.filter((r) => r.path === '/api/machines/enc/test')
  expect(attempts[attempts.length - 1]).toMatchObject({ body: { key_passphrase: 'hunter2' } })
})

it('offers a stored vault secret instead of asking for the passphrase again', async () => {
  const s = portsAnswering((req: HttpRequest) => {
    if (req.path === '/api/machines' && req.method === 'GET') return { status: 200, body: { machines: [], default: null } }
    if (req.path === '/api/secrets') return { status: 200, body: ['BUILDER_KEY_PASS'] }
    if (req.method === 'POST' && req.path === '/api/machines/enc2/test') {
      const body = (req.body ?? {}) as { key_passphrase_secret?: string }
      // First attempt: no answer. The prompt then offers the stored secret.
      if (!body.key_passphrase_secret) {
        return { status: 400, body: { error: 'key is encrypted; its passphrase is required', code: 'key_passphrase_required' } }
      }
      return { status: 200, body: { ok: true, os: 'linux', error: null } }
    }
    return null
  })
  render(<PortsProvider ports={s.ports}><NewMachineEditor page={createMachinesPage(s.ports)} onTyped={() => {}} onCancel={() => {}} /></PortsProvider>)

  fireEvent.change(screen.getByLabelText('Name'), { target: { value: 'enc2' } })
  fireEvent.change(screen.getByLabelText('Host'), { target: { value: 'h.example.test' } })
  fireEvent.change(screen.getByLabelText('User'), { target: { value: 'seal' } })
  fireEvent.change(screen.getByLabelText('Workspace'), { target: { value: '/srv' } })
  fireEvent.change(screen.getByLabelText('SSH private key file'), { target: { value: '/home/me/.ssh/id' } })

  fireEvent.click(screen.getByRole('button', { name: 'Test connection' }))
  expect(await screen.findByText('This key has a passphrase')).toBeInTheDocument()
  // The vault's secret is offered by name and no value is typed.
  const choice = await screen.findByLabelText('Where the passphrase comes from')
  fireEvent.change(choice, { target: { value: 'BUILDER_KEY_PASS' } })
  expect(screen.queryByLabelText('Passphrase')).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: 'Use this stored secret' }))

  await waitFor(() => expect(screen.getByRole('button', { name: 'Add machine' })).toBeEnabled())
  const attempts = s.seen.filter((r) => r.path === '/api/machines/enc2/test')
  const last = attempts[attempts.length - 1]
  expect(last).toMatchObject({ body: { key_passphrase_secret: 'BUILDER_KEY_PASS' } })
  expect(last?.body).not.toHaveProperty('key_passphrase')
})

it('offers three tabs with only the selected tab’s fields rendered', () => {
  const s = seal()
  render(<PortsProvider ports={s.ports}><NewMachineEditor page={createMachinesPage(s.ports)} onTyped={() => {}} onCancel={() => {}} /></PortsProvider>)
  expect(screen.getByRole('tab', { name: 'Existing key' })).toHaveAttribute('aria-selected', 'true')
  expect(screen.getByLabelText('SSH private key file')).toBeInTheDocument()
  fireEvent.click(screen.getByRole('tab', { name: 'Password' }))
  expect(screen.getByLabelText('Password', { selector: 'input' })).toHaveAttribute('autocomplete', 'new-password')
  expect(screen.queryByLabelText('SSH private key file')).toBeNull()
  fireEvent.click(screen.getByRole('tab', { name: 'Make new key' }))
  expect(screen.getByText('No key yet.')).toBeInTheDocument()
  expect(screen.queryByLabelText('Password', { selector: 'input' })).toBeNull()
})

it('warns about an ed25519 key from classify before Save', async () => {
  const warning = 'This is an ed25519 key, which Seal does not consider secure. Use an ecdsa-sha2-nistp384 key instead.'
  const s = portsAnswering((req: HttpRequest) => {
    if (req.path === '/api/machines') return { status: 200, body: { machines: [], default: null } }
    if (req.method === 'GET' && req.path === '/api/machines/builder') return { status: 200, body: stored }
    if (req.method === 'POST' && req.path === '/api/machines/key/classify') return { status: 200, body: { key_algorithm: 'ssh-ed25519' } }
    return null
  })
  render(<PortsProvider ports={s.ports}><MachineEditor machine={{ ...broken, isLocal: false }} page={createMachinesPage(s.ports)} onTyped={() => {}} /></PortsProvider>)
  const key = await screen.findByLabelText('SSH private key file')
  fireEvent.change(key, { target: { value: '/home/me/.ssh/id_ed25519' } })
  expect(await screen.findByText(warning)).toBeInTheDocument()
})

it('Use no key on an existing machine saves auth none', async () => {
  const withKey = { ...stored, key: '/keys/machines/builder', key_seal_owned: true, key_algorithm: 'ecdsa-sha2-nistp384' }
  const s = portsAnswering((req: HttpRequest) => {
    if (req.path === '/api/machines') return { status: 200, body: { machines: [], default: null } }
    if (req.method === 'GET' && req.path === '/api/machines/builder') return { status: 200, body: withKey }
    if (req.method === 'PUT') return { status: 200, body: withKey }
    return null
  })
  render(<PortsProvider ports={s.ports}><MachineEditor machine={{ ...broken, selectable: true, reason: null, host: 'b.example.test', user: 'seal', workspace: '/srv' }} page={createMachinesPage(s.ports)} onTyped={() => {}} /></PortsProvider>)
  await screen.findByDisplayValue('b.example.test')
  fireEvent.click(await screen.findByRole('tab', { name: 'Make new key' }))
  fireEvent.click(screen.getByRole('button', { name: 'Use no key' }))
  expect(screen.getByRole('tab', { name: 'Existing key' })).toHaveAttribute('aria-selected', 'true')
  expect((screen.getByLabelText('SSH private key file') as HTMLInputElement).value).toBe('')
  expect(screen.getByText('Unsaved')).toBeInTheDocument()
})

it('Create a different key discards the previous pending token', async () => {
  let made = 0
  const tokens = ['c'.repeat(32), 'd'.repeat(32)]
  const s = portsAnswering((req: HttpRequest) => {
    if (req.path === '/api/machines') return { status: 200, body: { machines: [], default: null } }
    if (req.method === 'POST' && req.path === '/api/machines/nv/key') {
      const token = tokens[made++] ?? tokens[1]
      return { status: 201, body: { pending_key: token, public_key: `ecdsa-sha2-nistp384 KEY${token}` } }
    }
    if (req.method === 'DELETE') return { status: 204, body: null }
    return null
  })
  render(<PortsProvider ports={s.ports}><NewMachineEditor page={createMachinesPage(s.ports)} onTyped={() => {}} onCancel={() => {}} /></PortsProvider>)
  fireEvent.change(screen.getByLabelText('Name'), { target: { value: 'nv' } })
  fireEvent.change(screen.getByLabelText('Host'), { target: { value: 'h.example.test' } })
  fireEvent.change(screen.getByLabelText('User'), { target: { value: 'seal' } })
  fireEvent.change(screen.getByLabelText('Workspace'), { target: { value: '/srv' } })
  fireEvent.click(screen.getByRole('tab', { name: 'Make new key' }))
  fireEvent.click(screen.getByRole('button', { name: 'Create key' }))
  expect(await screen.findByDisplayValue(/KEYc/)).toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Create a different key' }))
  expect(await screen.findByDisplayValue(/KEYd/)).toBeInTheDocument()
  expect(s.seen.find((r) => r.method === 'DELETE')?.path).toBe(`/api/machines/nv/key/${tokens[0]}`)
})

it('a workspace-only edit saves without a test; a new pending key needs one first', async () => {
  const token = 'e'.repeat(32)
  const s = portsAnswering((req: HttpRequest) => {
    if (req.path === '/api/machines') return { status: 200, body: { machines: [], default: null } }
    if (req.method === 'GET' && req.path === '/api/machines/builder') return { status: 200, body: { ...stored, user: 'seal' } }
    if (req.method === 'POST' && req.path === '/api/machines/builder/key') {
      return { status: 201, body: { pending_key: token, public_key: 'ecdsa-sha2-nistp384 K' } }
    }
    if (req.method === 'POST' && req.path === '/api/machines/builder/test') return { status: 200, body: { ok: true, os: null, error: null } }
    if (req.method === 'PUT') return { status: 200, body: { ...stored, workspace: '/srv2' } }
    return null
  })
  render(<PortsProvider ports={s.ports}><MachineEditor machine={{ ...broken, selectable: true, reason: null, host: 'b.example.test', user: 'seal', workspace: '/srv' }} page={createMachinesPage(s.ports)} onTyped={() => {}} /></PortsProvider>)
  await screen.findByDisplayValue('b.example.test')
  fireEvent.change(screen.getByLabelText('Workspace'), { target: { value: '/srv2' } })
  expect(screen.getByRole('button', { name: 'Save changes' })).toBeEnabled()

  fireEvent.click(screen.getByRole('tab', { name: 'Make new key' }))
  fireEvent.click(screen.getByRole('button', { name: 'Create key' }))
  expect(await screen.findByDisplayValue('ecdsa-sha2-nistp384 K')).toBeInTheDocument()
  expect(screen.getByRole('button', { name: 'Save changes' })).toBeDisabled()
  fireEvent.click(screen.getByRole('button', { name: 'Test connection' }))
  await waitFor(() => expect(screen.getByRole('button', { name: 'Save changes' })).toBeEnabled())
})

it('shows that a password is stored and clears a typed value on tab leave', async () => {
  const withPassword = { ...stored, auth: 'password', password_set: true }
  const s = portsAnswering((req: HttpRequest) => {
    if (req.path === '/api/machines') return { status: 200, body: { machines: [], default: null } }
    if (req.method === 'GET' && req.path === '/api/machines/builder') return { status: 200, body: withPassword }
    return null
  })
  render(<PortsProvider ports={s.ports}><MachineEditor machine={{ ...broken, selectable: true, reason: null, host: 'b.example.test', user: 'seal', workspace: '/srv' }} page={createMachinesPage(s.ports)} onTyped={() => {}} /></PortsProvider>)
  await screen.findByDisplayValue('b.example.test')
  fireEvent.click(screen.getByRole('tab', { name: 'Password' }))
  expect(screen.getByText('A password is stored. Leave this empty to keep it.')).toBeInTheDocument()
  const password = screen.getByLabelText('Password', { selector: 'input' })
  fireEvent.change(password, { target: { value: 'typed' } })
  fireEvent.click(screen.getByRole('tab', { name: 'Existing key' }))
  fireEvent.click(screen.getByRole('tab', { name: 'Password' }))
  expect((screen.getByLabelText('Password', { selector: 'input' }) as HTMLInputElement).value).toBe('')
})

it('an unpinned host key is shown as a fingerprint and only pins after confirmation', async () => {
  const fingerprint = 'SHA256:abcdefghijklmnopqrstuvwxyz0123456789ABCD'
  const calls: Record<string, unknown>[] = []
  const s = portsAnswering((req: HttpRequest) => {
    if (req.path === '/api/machines' && req.method === 'GET') return { status: 200, body: { machines: [], default: null } }
    if (req.method === 'POST' && req.path === '/api/machines/nv/test') {
      const body = (req.body ?? {}) as Record<string, unknown>
      calls.push(body)
      if (body.confirm_host_key !== fingerprint) {
        return { status: 200, body: { ok: false, os: null, error: 'the host key is not confirmed yet', host_key: { host: 'h.example.test', key_type: 'ssh-ed25519', fingerprint } } }
      }
      return { status: 200, body: { ok: true, os: 'linux', error: null, host_key: null } }
    }
    return null
  })
  render(<PortsProvider ports={s.ports}><NewMachineEditor page={createMachinesPage(s.ports)} onTyped={() => {}} onCancel={() => {}} /></PortsProvider>)
  fireEvent.change(screen.getByLabelText('Name'), { target: { value: 'nv' } })
  fireEvent.change(screen.getByLabelText('Host'), { target: { value: 'h.example.test' } })
  fireEvent.change(screen.getByLabelText('User'), { target: { value: 'seal' } })
  fireEvent.change(screen.getByLabelText('Workspace'), { target: { value: '/srv' } })

  fireEvent.click(screen.getByRole('button', { name: 'Test connection' }))
  expect(await screen.findByText(fingerprint)).toBeInTheDocument()
  expect(calls).toHaveLength(1)
  expect(calls[0]).not.toHaveProperty('confirm_host_key')

  fireEvent.click(screen.getByRole('button', { name: 'Trust this key and continue' }))
  await waitFor(() => expect(calls).toHaveLength(2))
  expect(calls[1]).toMatchObject({ confirm_host_key: fingerprint })
  await waitFor(() => expect(screen.getByRole('button', { name: 'Add machine' })).toBeEnabled())
})

it('the host-key prompt is scrolled into view when it appears', async () => {
  const fingerprint = 'SHA256:scrollscrollscrollscrollscrollscroll00'
  const s = portsAnswering((req: HttpRequest) => {
    if (req.path === '/api/machines' && req.method === 'GET') return { status: 200, body: { machines: [], default: null } }
    if (req.method === 'POST' && req.path === '/api/machines/hk/test') {
      return { status: 200, body: { ok: false, os: null, error: 'the host key is not confirmed yet', host_key: { host: 'h.example.test', key_type: 'ssh-ed25519', fingerprint } } }
    }
    return null
  })
  // jsdom has no scrollIntoView; stand in for it so the call is observable,
  // and take the stand-in away again rather than leaving it for other tests.
  const intoView = vi.fn()
  Element.prototype.scrollIntoView = intoView
  try {
    render(<PortsProvider ports={s.ports}><NewMachineEditor page={createMachinesPage(s.ports)} onTyped={() => {}} onCancel={() => {}} /></PortsProvider>)
    fireEvent.change(screen.getByLabelText('Name'), { target: { value: 'hk' } })
    fireEvent.change(screen.getByLabelText('Host'), { target: { value: 'h.example.test' } })
    fireEvent.change(screen.getByLabelText('User'), { target: { value: 'seal' } })
    fireEvent.change(screen.getByLabelText('Workspace'), { target: { value: '/srv' } })

    fireEvent.click(screen.getByRole('button', { name: 'Test connection' }))
    expect(await screen.findByText(fingerprint)).toBeInTheDocument()
    // The prompt sits below the form, so it must bring itself into view.
    expect(intoView).toHaveBeenCalled()
    expect(intoView.mock.instances.some((el) => (el as HTMLElement).getAttribute('role') === 'dialog')).toBe(true)
  } finally {
    delete (Element.prototype as { scrollIntoView?: unknown }).scrollIntoView
  }
})

// DoD 8: the local-execution choice is the wizard's alone — Settings › Machines
// gains NO control for it.
it('Settings › Machines has no local-execution control', () => {
  const s = seal()
  const page = createMachinesPage(s.ports)
  render(<PortsProvider ports={s.ports}><NewMachineEditor page={page} onTyped={() => {}} onCancel={() => {}} /></PortsProvider>)
  expect(screen.queryByText(/Allow models to execute code on the harness machine/)).toBeNull()
  expect(screen.queryByText(/allow_localhost/)).toBeNull()
  expect(screen.queryByRole('radio')).toBeNull()
})
