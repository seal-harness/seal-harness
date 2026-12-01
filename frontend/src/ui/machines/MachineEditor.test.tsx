import { fireEvent, render, screen } from '@testing-library/react'
import type { Machine } from '../../core/api/machines'
import { createMachinesPage } from '../../core/machines/machines'
import type { HttpRequest } from '../../core/ports'
import { PortsProvider } from '../bind/core'
import { portsAnswering } from '../setup/testing'
import { LocalMachine, MachineEditor } from './MachineEditor'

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
