import { useState } from 'react'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'
import type { HttpRequest, HttpResponse } from '../../core/ports'
import type { ApiError } from '../../core/api/client'
import { PortsProvider } from '../bind/core'
import { MachineStep } from './MachineStep'
import { portsAnswering, stubMatchMedia } from './testing'
import type { RailStep } from './parts'

beforeEach(stubMatchMedia)
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

const rail: RailStep[] = []

type Props = Partial<React.ComponentProps<typeof MachineStep>>

function show(over: Props = {}, route: (req: HttpRequest) => HttpResponse | null = () => ({ status: 200, body: { machines: [], default: null } })) {
  const fake = portsAnswering(route)
  const calls = { record: [] as boolean[], stage: [] as (boolean | null)[], added: 0, cont: 0, skip: 0, reopen: 0, reload: 0 }
  // A parent that holds the staged choice, as the flow does: `onStage` feeds
  // `choice` back, so a click is visible as the selected radio.
  function Host() {
    const [choice, setChoice] = useState<boolean | null>(over.choice ?? null)
    return (
      <MachineStep rail={rail} step={{ id: 'machines', required: false, status: 'pending', code: 'no_machines', detail: 'Optional: add a remote machine.', actions: ['configure'] }}
        reach={0} allowLocalhost={false} hardened={false} recorded={false} busy={false} failure={null} defaultFailed={false} choice={choice}
        onRecord={(a) => calls.record.push(a)} onStage={(a) => { setChoice(a); calls.stage.push(a) }}
        onAdded={() => { calls.added++ }} onContinue={() => { calls.cont++ }} onSkip={() => { calls.skip++ }}
        onReopen={() => { calls.reopen++ }} onReload={() => { calls.reload++ }}
        {...over} />
    )
  }
  render(<PortsProvider ports={fake.ports}><Host /></PortsProvider>)
  return { ...fake, calls }
}

it('E1: the risky answer carries the Notice and the Not recommended pill, unpicked', () => {
  show()
  expect(screen.getByText('Executing models’ code on this machine is unsafe')).toBeVisible()
  expect(screen.getByText(/mistakes made by the AI to delete or corrupt important data/)).toBeVisible()
  expect(screen.getByText('Not recommended')).toBeVisible()
})

it('E2: both answers are selectable even with no machine reached', () => {
  const t = show()
  const no = screen.getByRole('radio', { name: /only on the machines you add/ })
  expect(no).toBeEnabled()
  fireEvent.click(no)
  expect(t.calls.stage).toContain(false)
})

it('E3: Record sends the staged answer', () => {
  const t = show()
  const no = screen.getByRole('radio', { name: /only on the machines you add/ })
  fireEvent.click(no)
  fireEvent.click(screen.getByRole('button', { name: 'Record this choice' }))
  expect(t.calls.record).toEqual([false])
})

it('E4: Record is disabled until an answer is chosen', () => {
  show()
  expect(screen.getByRole('button', { name: 'Record this choice' })).toBeDisabled()
})

it('E5: once recorded the card is static text and the button is gone', () => {
  show({ recorded: true, allowLocalhost: false })
  expect(screen.queryByRole('button', { name: 'Record this choice' })).toBeNull()
  expect(screen.getByText(/Recorded: commands run only on the machines you add/)).toBeVisible()
})

it('E6: a hardened build offers only the remote answer', () => {
  show({ hardened: true })
  expect(screen.getByText(/This build has no local executor/)).toBeVisible()
  expect(screen.queryByRole('radio')).toBeNull()
})

it('E7: a refusal is an alert, and a vault-closed failure offers Reopen the vault', () => {
  const failure: ApiError = { kind: 'refused', message: 'the vault is locked', code: 'vault_locked' }
  const t = show({ failure })
  expect(screen.getByRole('alert')).toHaveTextContent('the vault is locked')
  fireEvent.click(screen.getByRole('button', { name: 'Reopen the vault' }))
  expect(t.calls.reopen).toBe(1)
})

it('E8: the footer is one primary: Add machine while the form shows, Not now always offered', () => {
  show()
  expect(screen.getByRole('button', { name: 'Not now' })).toBeEnabled()
  expect(screen.getByRole('button', { name: /Add machine/ })).toBeDisabled()   // mustTest: nothing tested yet
  expect(screen.queryByRole('button', { name: 'Continue' })).toBeNull()
})

it('E9: the local-execution default line shows when the record was partial', () => {
  show({ recorded: true, allowLocalhost: false, defaultFailed: true })
  expect(screen.getByText(/No machine is the default yet/)).toBeVisible()
})

it('E10: an unreadable machine list is a Notice with Check again, the form is not offered', () => {
  const t = show({ step: { id: 'machines', required: false, status: 'blocked', code: 'machines_unreadable', detail: 'Seal could not read its list of machines.', actions: ['recheck'] } })
  expect(screen.getByText('Seal could not read its list of machines')).toBeVisible()
  expect(screen.queryByLabelText('Name')).toBeNull()
  fireEvent.click(screen.getByRole('button', { name: 'Check again' }))
  expect(t.calls.reload).toBe(1)
  expect(screen.getByRole('button', { name: 'Not now' })).toBeEnabled()
  // The form is not on screen, so the primary is Continue, not a dead Add machine.
  expect(screen.getByRole('button', { name: 'Continue' })).toBeEnabled()
  expect(screen.queryByRole('button', { name: /Add machine/ })).toBeNull()
})

it('E11: the machine list is loaded on entry so the duplicate-name check is live', async () => {
  const t = show({}, (req) => req.path === '/api/machines'
    ? { status: 200, body: { machines: [{ name: 'taken', host: null, user: null, port: null, workspace: null, is_default: false, is_local: false, selectable: true, reason: null, summary: null }], default: null } }
    : { status: 200, body: {} })
  await waitFor(() => expect(t.seen.some((q) => q.path === '/api/machines')).toBe(true))
})

it('E11b: Not now with local execution disabled and no reached machine asks for confirmation', () => {
  const t = show({ recorded: true, allowLocalhost: false })
  fireEvent.click(screen.getByRole('button', { name: 'Not now' }))
  expect(screen.getByRole('dialog')).toHaveTextContent('You will not be able to run any tool calls')
  expect(t.calls.skip).toBe(0)
  fireEvent.click(screen.getByRole('button', { name: 'Cancel' }))
  expect(screen.queryByRole('dialog')).toBeNull()
  expect(t.calls.skip).toBe(0)
  fireEvent.click(screen.getByRole('button', { name: 'Not now' }))
  fireEvent.click(screen.getByRole('button', { name: 'Continue without a machine' }))
  expect(t.calls.skip).toBe(1)
})

it('E11c: Not now with local execution disabled but a reached machine skips directly', () => {
  const t = show({ recorded: true, allowLocalhost: false, reach: 1 })
  fireEvent.click(screen.getByRole('button', { name: 'Not now' }))
  expect(screen.queryByRole('dialog')).toBeNull()
  expect(t.calls.skip).toBe(1)
})

it('E11d: a staged answer that was not recorded leaves local execution allowed, so Not now does not warn', () => {
  const t = show({ choice: false, recorded: false })
  fireEvent.click(screen.getByRole('button', { name: 'Not now' }))
  expect(screen.queryByRole('dialog')).toBeNull()
  expect(t.calls.skip).toBe(1)
})

it('E12: a duplicate name is refused before anything is sent', async () => {
  const taken = { name: 'taken', host: null, user: null, port: null, workspace: null, is_default: false, is_local: false, selectable: true, reason: null, summary: null }
  const t = show({}, (req) => req.path === '/api/machines'
    ? { status: 200, body: { machines: [taken], default: null } }
    : { status: 200, body: {} })
  await waitFor(() => expect(t.seen.some((q) => q.path === '/api/machines')).toBe(true))
  fireEvent.change(screen.getByLabelText('Name'), { target: { value: 'taken' } })
  expect(await screen.findByText(/already exists/)).toBeVisible()
  // ...and the primary stays disabled, so nothing can be sent.
  expect(screen.getByRole('button', { name: /Add machine/ })).toBeDisabled()
  expect(t.seen.filter((q) => q.method === 'POST')).toEqual([])
})

// ── Adding a machine: the save, then the test of the stored row ────────────

const detail = (name: string, auth: 'password' | null = null) => ({
  name, host: 'h.example.test', user: 'seal', port: 22, workspace: '/srv', is_default: false, is_local: false,
  key: null, key_public: null, key_algorithm: null, auth, password_set: auth === 'password', key_seal_owned: false, os: null,
})

/** Answer create + the post-save test; `testOk` is what the test answers. */
const addRoute = (testOk: boolean, auth: 'password' | null = null) => (req: HttpRequest): HttpResponse | null => {
  if (req.path === '/api/machines' && req.method === 'GET') return { status: 200, body: { machines: [], default: null } }
  if (req.path === '/api/machines' && req.method === 'POST') return { status: 201, body: detail('builder', auth) }
  if (req.path === '/api/machines/builder/test') return { status: 200, body: { ok: testOk, os: testOk ? 'linux' : null, error: testOk ? null : 'nothing answered', host_key: null } }
  return null
}

const fillForm = () => {
  fireEvent.change(screen.getByLabelText('Name'), { target: { value: 'builder' } })
  fireEvent.change(screen.getByLabelText('Host'), { target: { value: 'h.example.test' } })
  fireEvent.change(screen.getByLabelText('User'), { target: { value: 'seal' } })
  fireEvent.change(screen.getByLabelText('Workspace'), { target: { value: '/srv' } })
}

it('E13: a machine added in the wizard is tested again once saved', async () => {
  const t = show({}, addRoute(true))
  fillForm()
  // The form's own Test connection passes first; then Add is allowed.
  fireEvent.click(screen.getByRole('button', { name: 'Test connection' }))
  await waitFor(() => expect(screen.getByRole('button', { name: /Add machine/ })).toBeEnabled())
  fireEvent.click(screen.getByRole('button', { name: /Add machine/ }))

  // The POST that saves, then the POST that tests the stored row with no body.
  await waitFor(() => expect(t.seen.some((q) => q.method === 'POST' && q.path === '/api/machines/builder/test')).toBe(true))
  const posts = t.seen.filter((q) => q.method === 'POST').map((q) => q.path)
  expect(posts).toContain('/api/machines')
  expect(posts[posts.length - 1]).toBe('/api/machines/builder/test')
  const test = t.seen.filter((q) => q.path === '/api/machines/builder/test')
  // The post-save test names no fields: it tests the stored row.
  expect(test[test.length - 1]?.body).toEqual({})
  // ...and the setup state is read again so `reached_machines` reflects it.
  await waitFor(() => expect(t.calls.added).toBe(1))
  await waitFor(() => expect(screen.getByRole('list', { name: 'Machines you added' })).toHaveTextContent('builder'))
  expect(screen.getByRole('list', { name: 'Machines you added' })).not.toHaveTextContent('could not reach it again')
  // After a machine is added the way on is Continue: Not now is redundant.
  expect(screen.getByRole('button', { name: 'Continue' })).toBeEnabled()
  expect(screen.queryByRole('button', { name: 'Not now' })).toBeNull()
})

it('E14: when the post-save test fails, the machine stays added and the page says so', async () => {
  const t = show({}, addRoute(false))
  fillForm()
  fireEvent.click(screen.getByRole('button', { name: 'Test connection' }))
  await waitFor(() => expect(screen.getByRole('button', { name: /Add machine/ })).toBeEnabled())
  fireEvent.click(screen.getByRole('button', { name: /Add machine/ }))

  await waitFor(() => expect(screen.getByRole('list', { name: 'Machines you added' })).toHaveTextContent('Added, but Seal could not reach it again.'))
  // Nothing is rolled back: the machine is still listed.
  expect(screen.getByRole('list', { name: 'Machines you added' })).toHaveTextContent('builder')
  expect(t.calls.added).toBe(1)
})

it('E15: a password machine is still tested as a password machine after it is saved', async () => {
  const t = show({}, addRoute(true, 'password'))
  fillForm()
  fireEvent.click(screen.getByRole('tab', { name: 'Password' }))
  // By id: the tabpanel is labelled by the Password tab, so a label query
  // matches two elements.
  fireEvent.change(document.getElementById('mPassword')!, { target: { value: 'hunter2' } })
  fireEvent.click(screen.getByRole('button', { name: 'Test connection' }))
  await waitFor(() => expect(screen.getByRole('button', { name: /Add machine/ })).toBeEnabled())
  fireEvent.click(screen.getByRole('button', { name: /Add machine/ }))
  await waitFor(() => expect(t.seen.filter((q) => q.path === '/api/machines/builder/test')).toHaveLength(2))
  const tests = t.seen.filter((q) => q.path === '/api/machines/builder/test')
  // The first test carried the typed password; the post-save one names only
  // the auth mode, because the password is in the vault by then.
  expect(tests[0]?.body).toMatchObject({ auth: 'password', password: 'hunter2' })
  // Saying nothing would test it as a machine with no credentials at all.
  expect(tests[1]?.body).toEqual({ auth: 'password' })
  // Let the add settle, so no state update lands after the test ends.
  await waitFor(() => expect(t.calls.added).toBe(1))
  await waitFor(() => expect(screen.getByRole('list', { name: 'Machines you added' })).toHaveTextContent('builder'))
})
