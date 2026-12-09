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
const stored = { name: 'builder', host: 'b.example.test', user: '', port: 22, workspace: '/srv', is_default: false, is_local: false }

function seal() {
  return portsAnswering((req: HttpRequest) => {
    if (req.path === '/api/machines') return { status: 200, body: { machines: [], default: null } }
    if (req.method === 'GET' && req.path === '/api/machines/builder') return { status: 200, body: stored }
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
  expect(save).toBeEnabled()
  fireEvent.click(save)
  expect(await screen.findByText(/Saved/)).toBeInTheDocument()
  expect(s.seen.find((r) => r.method === 'PUT')).toMatchObject({ path: '/api/machines/builder', body: { host: 'b.example.test', user: 'seal', port: 22, workspace: '/srv' } })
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

it('Make a key in the Add machine form asks Seal to make one, and saving sends it', async () => {
  // The regression: the button did nothing because the Add form never received
  // an onGenerate handler, and because "generate" was carried as an empty key
  // string that the body builder dropped. Both failures were silent.
  const s = portsAnswering((req: HttpRequest) => {
    if (req.path === '/api/machines' && req.method === 'GET') return { status: 200, body: { machines: [], default: null } }
    if (req.method === 'POST' && req.path === '/api/machines/nv/test') {
      // The test carries the fields that are not saved yet.
      return { status: 200, body: { ok: true, os: 'linux', error: null } }
    }
    if (req.method === 'POST' && req.path === '/api/machines') {
      return { status: 201, body: { name: 'nv', host: 'h.example.test', user: 'seal', port: 22, workspace: '/srv', is_default: false, is_local: false, key: '/home/me/.seal/keys/machines/nv', key_public: 'ssh-ed25519 AAAAnv', os: 'linux' } }
    }
    return null
  })
  render(<PortsProvider ports={s.ports}><NewMachineEditor page={createMachinesPage(s.ports)} onTyped={() => {}} onCancel={() => {}} /></PortsProvider>)

  fireEvent.change(screen.getByLabelText('Name'), { target: { value: 'nv' } })
  fireEvent.change(screen.getByLabelText('Host'), { target: { value: 'h.example.test' } })
  fireEvent.change(screen.getByLabelText('User'), { target: { value: 'seal' } })
  fireEvent.change(screen.getByLabelText('Workspace'), { target: { value: '/srv' } })

  // The Key box is now locked, and the form says what will happen.
  fireEvent.click(screen.getByRole('button', { name: 'Make a key' }))
  expect(screen.getByLabelText('Key')).toBeDisabled()
  expect(screen.getByText(/Seal will make a key when you save/)).toBeInTheDocument()

  // A machine Seal has not reached cannot be added.
  expect(screen.getByRole('button', { name: 'Add machine' })).toBeDisabled()
  expect(screen.getByText(/Test the connection first/)).toBeInTheDocument()
  fireEvent.click(screen.getByRole('button', { name: 'Test connection' }))
  await waitFor(() => expect(screen.getByRole('button', { name: 'Add machine' })).toBeEnabled())
  // The test reached the machine Seal is about to add, with the unsaved fields.
  expect(s.seen.find((r) => r.path === '/api/machines/nv/test')).toMatchObject({
    body: { host: 'h.example.test', user: 'seal', workspace: '/srv', key: '' },
  })

  fireEvent.click(screen.getByRole('button', { name: 'Add machine' }))
  // The form closes on success (onTyped(false)); what matters here is the body.
  await waitFor(() => expect(s.seen.some((r) => r.path === '/api/machines' && r.method === 'POST')).toBe(true))
  expect(s.seen.find((r) => r.path === '/api/machines' && r.method === 'POST')).toMatchObject({
    path: '/api/machines',
    body: { name: 'nv', host: 'h.example.test', user: 'seal', workspace: '/srv', key: '' },
  })
})

it('Make a key can be taken back before saving', () => {
  const s = portsAnswering(() => ({ status: 200, body: { machines: [], default: null } }))
  render(<PortsProvider ports={s.ports}><NewMachineEditor page={createMachinesPage(s.ports)} onTyped={() => {}} onCancel={() => {}} /></PortsProvider>)
  fireEvent.click(screen.getByRole('button', { name: 'Make a key' }))
  expect(screen.getByLabelText('Key')).toBeDisabled()
  // The field's own Cancel, not the page's: both are labelled Cancel.
  fireEvent.click(screen.getByRole('button', { name: 'Cancel make a key' }))
  expect(screen.getByLabelText('Key')).toBeEnabled()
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
  fireEvent.change(screen.getByLabelText('Key'), { target: { value: '/home/me/.ssh/id' } })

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
