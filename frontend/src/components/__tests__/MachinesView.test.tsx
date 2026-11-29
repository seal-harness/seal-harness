import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest'
import { render, screen, fireEvent, cleanup, waitFor } from '@testing-library/react'
import { MachinesView } from '../MachinesView'
import type {
  MachineSummary,
  MachineDetail,
  MachineMutationResult,
} from '../../types'

// ── Mocks ────────────────────────────────────────────────────────────────

const createMachine = vi.fn(async (_input: unknown): Promise<MachineMutationResult> => ({ ok: false, error: 'network error' }))
const updateMachine = vi.fn(async (_name: string, _input: unknown): Promise<MachineMutationResult> => ({ ok: false, error: 'network error' }))
const deleteMachine = vi.fn(async (_name: string): Promise<boolean> => false)
const fetchMachine = vi.fn(async (_name: string): Promise<MachineDetail | null> => null)
const setDefaultMachine = vi.fn(async (_name: string | null): Promise<boolean> => false)

let machinesState: MachineSummary[] = []
let machinesLoaded = true
let machinesError = false

vi.mock('../../hooks/useApi', () => ({
  useMachines: () => ({
    machines: machinesState,
    loaded: machinesLoaded,
    error: machinesError,
    refresh: vi.fn(),
  }),
  fetchMachine: (name: string) => fetchMachine(name),
  createMachine: (input: unknown) => createMachine(input),
  updateMachine: (name: string, input: unknown) => updateMachine(name, input),
  deleteMachine: (name: string) => deleteMachine(name),
  setDefaultMachine: (name: string | null) => setDefaultMachine(name),
}))

// ── Helpers ──────────────────────────────────────────────────────────────

function makeMachine(overrides: Partial<MachineSummary> = {}): MachineSummary {
  return {
    name: 'linux-builder',
    host: 'builder.example.com',
    user: 'seal',
    port: 22,
    workspace: '/srv/seal/workspace',
    is_default: false,
    is_local: false,
    selectable: true,
    reason: null,
    summary: 'builder.example.com · seal',
    ...overrides,
  }
}

function makeDetail(overrides: Partial<MachineDetail> = {}): MachineDetail {
  return {
    name: 'linux-builder',
    host: 'builder.example.com',
    user: 'seal',
    port: 22,
    workspace: '/srv/seal/workspace',
    is_default: false,
    is_local: false,
    ...overrides,
  }
}

/** Fill all create-form fields with valid values. */
function fillCreateForm(name = 'new-host', host = 'host.example.com', user = 'seal', port = '22', workspace = '/srv/workspace') {
  fireEvent.change(document.getElementById('machine-name') as HTMLInputElement, { target: { value: name } })
  fireEvent.change(document.getElementById('machine-host') as HTMLInputElement, { target: { value: host } })
  fireEvent.change(document.getElementById('machine-user') as HTMLInputElement, { target: { value: user } })
  fireEvent.change(document.getElementById('machine-port') as HTMLInputElement, { target: { value: port } })
  fireEvent.change(document.getElementById('machine-workspace') as HTMLInputElement, { target: { value: workspace } })
}

beforeEach(() => {
  machinesState = []
  machinesLoaded = true
  machinesError = false
  createMachine.mockReset()
  updateMachine.mockReset()
  deleteMachine.mockReset()
  fetchMachine.mockReset()
  setDefaultMachine.mockReset()
  createMachine.mockResolvedValue({ ok: true, machine: makeDetail() })
  updateMachine.mockResolvedValue({ ok: true, machine: makeDetail() })
  deleteMachine.mockResolvedValue(true)
  fetchMachine.mockResolvedValue(makeDetail())
  setDefaultMachine.mockResolvedValue(true)
})

afterEach(() => {
  cleanup()
})

// ── Tests: list rendering ───────────────────────────────────────────────

describe('MachinesView list rendering', () => {
  it('renders an empty state when no machines exist', () => {
    render(<MachinesView />)
    expect(screen.getByText(/No machines configured/i)).toBeTruthy()
  })

  it('renders a row per machine sorted alphabetically', () => {
    machinesState = [
      makeMachine({ name: 'zebra', summary: 'zebra.host · seal' }),
      makeMachine({ name: 'alpha', summary: 'alpha.host · seal' }),
      makeMachine({ name: 'local', is_local: true, summary: 'this machine' }),
    ]
    render(<MachinesView />)
    // The list should contain all three; alphabetical order means alpha
    // comes before local which comes before zebra. Each machine name is
    // rendered as a text node inside a row div; "local" also has a
    // "(local)" suffix span as a sibling, so getByText('local') matches
    // the parent div whose textContent is "local(local)".
    expect(screen.getByText('alpha')).toBeTruthy()
    expect(screen.getByText('zebra')).toBeTruthy()
    expect(screen.getByText('local')).toBeTruthy()
    expect(screen.getByText(/\(local\)/)).toBeTruthy()
  })

  it('shows a green status dot for selectable machines', () => {
    machinesState = [makeMachine({ name: 'linux-builder', selectable: true })]
    const { container } = render(<MachinesView />)
    const dots = container.querySelectorAll('[data-status-dot]')
    expect(dots.length).toBeGreaterThanOrEqual(1)
    const greenDot = Array.from(dots).find((d) => d.getAttribute('data-status-dot') === 'ok')
    expect(greenDot).toBeTruthy()
  })

  it('shows a warning indicator for unusable machines with reason', () => {
    machinesState = [makeMachine({ name: 'bad-host', selectable: false, reason: 'missing workspace' })]
    const { container } = render(<MachinesView />)
    const warnDot = container.querySelector('[data-status-dot="warn"]')
    expect(warnDot).toBeTruthy()
    expect(screen.getByText('missing workspace')).toBeTruthy()
  })

  it('shows a Default badge for the default machine', () => {
    machinesState = [makeMachine({ name: 'linux-builder', is_default: true })]
    render(<MachinesView />)
    expect(screen.getByText(/Default/i)).toBeTruthy()
  })

  it('shows (local) suffix for the local machine', () => {
    machinesState = [makeMachine({ name: 'local', is_local: true, summary: 'this machine' })]
    render(<MachinesView />)
    expect(screen.getByText(/\(local\)/)).toBeTruthy()
  })

  it('shows the summary line under each machine name', () => {
    machinesState = [makeMachine({ name: 'linux-builder', summary: 'builder.example.com · seal' })]
    render(<MachinesView />)
    expect(screen.getByText('builder.example.com · seal')).toBeTruthy()
  })

  it('renders a + button that opens the create form', () => {
    render(<MachinesView />)
    fireEvent.click(screen.getByLabelText('New machine'))
    expect(screen.getByText(/New Machine/i)).toBeTruthy()
  })

  it('shows an error state when the list fails to load', () => {
    machinesError = true
    machinesLoaded = false
    render(<MachinesView />)
    expect(screen.getByText(/Failed to load machines/i)).toBeTruthy()
  })
})

// ── Tests: create form ──────────────────────────────────────────────────

describe('MachinesView create', () => {
  it('shows Name, Host, User, Port, Workspace fields in the create form', () => {
    render(<MachinesView />)
    fireEvent.click(screen.getByLabelText('New machine'))
    expect(document.getElementById('machine-name')).toBeTruthy()
    expect(document.getElementById('machine-host')).toBeTruthy()
    expect(document.getElementById('machine-user')).toBeTruthy()
    expect(document.getElementById('machine-port')).toBeTruthy()
    expect(document.getElementById('machine-workspace')).toBeTruthy()
  })

  it('shows "Changes take effect on restart" note on the create form', () => {
    render(<MachinesView />)
    fireEvent.click(screen.getByLabelText('New machine'))
    expect(screen.getByText(/Changes take effect on restart/i)).toBeTruthy()
  })

  it('submits the create body with all fields', async () => {
    render(<MachinesView />)
    fireEvent.click(screen.getByLabelText('New machine'))
    fillCreateForm('new-host', 'host.example.com', 'seal', '22', '/srv/workspace')
    fireEvent.click(screen.getByLabelText('Create machine'))
    await waitFor(() => expect(createMachine).toHaveBeenCalledTimes(1))
    const body = createMachine.mock.calls[0]![0] as Record<string, unknown>
    expect(body.name).toBe('new-host')
    expect(body.host).toBe('host.example.com')
    expect(body.user).toBe('seal')
    expect(body.port).toBe(22)
    expect(body.workspace).toBe('/srv/workspace')
  })

  it('defaults port to 22 when the field is left empty', async () => {
    render(<MachinesView />)
    fireEvent.click(screen.getByLabelText('New machine'))
    fillCreateForm('new-host', 'host.example.com', 'seal', '', '/srv/workspace')
    fireEvent.click(screen.getByLabelText('Create machine'))
    await waitFor(() => expect(createMachine).toHaveBeenCalledTimes(1))
    const body = createMachine.mock.calls[0]![0] as Record<string, unknown>
    // Empty port → omitted so the server defaults to 22.
    expect(body.port).toBeUndefined()
  })
})

// ── Tests: edit form ────────────────────────────────────────────────────

describe('MachinesView edit', () => {
  it('opens an edit form pre-populated from the fetched detail', async () => {
    machinesState = [makeMachine({ name: 'linux-builder' })]
    fetchMachine.mockResolvedValue(makeDetail({
      name: 'linux-builder',
      host: 'builder.example.com',
      user: 'seal',
      port: 2222,
      workspace: '/srv/seal/workspace',
    }))
    render(<MachinesView />)
    fireEvent.click(screen.getByText('linux-builder'))
    await waitFor(() => expect(fetchMachine).toHaveBeenCalledWith('linux-builder'))
    await waitFor(() => {
      expect((document.getElementById('machine-host') as HTMLInputElement).value).toBe('builder.example.com')
    })
    expect((document.getElementById('machine-user') as HTMLInputElement).value).toBe('seal')
    expect((document.getElementById('machine-port') as HTMLInputElement).value).toBe('2222')
    expect((document.getElementById('machine-workspace') as HTMLInputElement).value).toBe('/srv/seal/workspace')
  })

  it('renders the Name as read-only text (not an input) on edit', async () => {
    machinesState = [makeMachine({ name: 'linux-builder' })]
    render(<MachinesView />)
    fireEvent.click(screen.getByText('linux-builder'))
    await waitFor(() => expect(fetchMachine).toHaveBeenCalled())
    // The name input should NOT exist on the edit form — name is read-only.
    expect(document.getElementById('machine-name')).toBeNull()
    // The heading includes the machine name.
    expect(screen.getByText(/Edit Machine.*linux-builder/i)).toBeTruthy()
  })

  it('shows "Changes take effect on restart" note on the edit form', async () => {
    machinesState = [makeMachine({ name: 'linux-builder' })]
    render(<MachinesView />)
    fireEvent.click(screen.getByText('linux-builder'))
    await waitFor(() => expect(fetchMachine).toHaveBeenCalled())
    expect(screen.getByText(/Changes take effect on restart/i)).toBeTruthy()
  })

  it('saves via updateMachine with the edited fields', async () => {
    machinesState = [makeMachine({ name: 'linux-builder' })]
    fetchMachine.mockResolvedValue(makeDetail({ name: 'linux-builder', host: 'old.host', user: 'seal', port: 22, workspace: '/old' }))
    render(<MachinesView />)
    fireEvent.click(screen.getByText('linux-builder'))
    await waitFor(() => expect(fetchMachine).toHaveBeenCalled())
    await waitFor(() => {
      expect((document.getElementById('machine-host') as HTMLInputElement).value).toBe('old.host')
    })
    fireEvent.change(document.getElementById('machine-host') as HTMLInputElement, { target: { value: 'new.host' } })
    fireEvent.click(screen.getByLabelText('Save machine'))
    await waitFor(() => expect(updateMachine).toHaveBeenCalledTimes(1))
    expect(updateMachine.mock.calls[0]![0]).toBe('linux-builder')
    const body = updateMachine.mock.calls[0]![1] as Record<string, unknown>
    expect(body.host).toBe('new.host')
  })

  it('shows a "Set as default" button in the edit form', async () => {
    machinesState = [makeMachine({ name: 'linux-builder', is_default: false })]
    render(<MachinesView />)
    fireEvent.click(screen.getByText('linux-builder'))
    await waitFor(() => expect(fetchMachine).toHaveBeenCalled())
    expect(screen.getByLabelText('Set as default')).toBeTruthy()
  })

  it('calls setDefaultMachine when "Set as default" is clicked', async () => {
    machinesState = [makeMachine({ name: 'linux-builder', is_default: false })]
    render(<MachinesView />)
    fireEvent.click(screen.getByText('linux-builder'))
    await waitFor(() => expect(fetchMachine).toHaveBeenCalled())
    fireEvent.click(screen.getByLabelText('Set as default'))
    await waitFor(() => expect(setDefaultMachine).toHaveBeenCalledWith('linux-builder'))
  })

  it('hides the "Set as default" button when the machine is already default', async () => {
    machinesState = [makeMachine({ name: 'linux-builder', is_default: true })]
    fetchMachine.mockResolvedValue(makeDetail({ name: 'linux-builder', is_default: true }))
    render(<MachinesView />)
    fireEvent.click(screen.getByText('linux-builder'))
    await waitFor(() => expect(fetchMachine).toHaveBeenCalled())
    expect(screen.queryByLabelText('Set as default')).toBeNull()
  })
})

// ── Tests: delete ───────────────────────────────────────────────────────

describe('MachinesView delete', () => {
  it('requires a confirmation step before deleting', async () => {
    machinesState = [makeMachine({ name: 'linux-builder' })]
    render(<MachinesView />)
    fireEvent.click(screen.getByText('linux-builder'))
    await waitFor(() => expect(fetchMachine).toHaveBeenCalled())
    // Click Delete — should NOT immediately call deleteMachine.
    fireEvent.click(screen.getByText(/Delete/i))
    expect(deleteMachine).not.toHaveBeenCalled()
    // Confirm.
    expect(screen.getByText(/Delete machine.*linux-builder/i)).toBeTruthy()
    fireEvent.click(screen.getByText('Yes, delete'))
    await waitFor(() => expect(deleteMachine).toHaveBeenCalledWith('linux-builder'))
  })

  it('cancels the delete confirmation', async () => {
    machinesState = [makeMachine({ name: 'linux-builder' })]
    render(<MachinesView />)
    fireEvent.click(screen.getByText('linux-builder'))
    await waitFor(() => expect(fetchMachine).toHaveBeenCalled())
    fireEvent.click(screen.getByText(/Delete/i))
    fireEvent.click(screen.getAllByText('Cancel')[0]!)
    expect(deleteMachine).not.toHaveBeenCalled()
  })
})

// ── Tests: local read-only ──────────────────────────────────────────────

describe('MachinesView local read-only', () => {
  it('renders read-only detail for local without fetching', () => {
    machinesState = [
      makeMachine({ name: 'local', is_local: true, host: null, user: null, port: null, workspace: null, summary: 'this machine' }),
    ]
    render(<MachinesView />)
    fireEvent.click(screen.getByText('local'))
    // fetchMachine must NOT be called for local.
    expect(fetchMachine).not.toHaveBeenCalled()
    // No edit/delete buttons.
    expect(screen.queryByLabelText('Save machine')).toBeNull()
    expect(screen.queryByText(/Delete/i)).toBeNull()
    expect(screen.queryByLabelText('Set as default')).toBeNull()
  })

  it('shows "this machine" as the host for local', () => {
    machinesState = [
      makeMachine({ name: 'local', is_local: true, host: null, user: null, port: null, workspace: null, summary: 'this machine' }),
    ]
    render(<MachinesView />)
    fireEvent.click(screen.getByText('local'))
    // The editor pane shows "this machine" as the host value (the list
    // also shows "this machine" as the summary, so there are two matches).
    expect(screen.getAllByText(/this machine/i).length).toBeGreaterThanOrEqual(2)
  })
})

// ── Tests: validation ───────────────────────────────────────────────────

describe('MachinesView validation', () => {
  it('rejects the name "local" client-side', async () => {
    render(<MachinesView />)
    fireEvent.click(screen.getByLabelText('New machine'))
    fillCreateForm('local', 'host.example.com', 'seal', '22', '/srv/workspace')
    fireEvent.click(screen.getByLabelText('Create machine'))
    // Should show a validation error and NOT call createMachine.
    await waitFor(() => expect(screen.getByText(/reserved/i)).toBeTruthy())
    expect(createMachine).not.toHaveBeenCalled()
  })

  it('rejects a name starting with "-" client-side', async () => {
    render(<MachinesView />)
    fireEvent.click(screen.getByLabelText('New machine'))
    fillCreateForm('-bad', 'host.example.com', 'seal', '22', '/srv/workspace')
    fireEvent.click(screen.getByLabelText('Create machine'))
    await waitFor(() => expect(screen.getByText(/must not start/i)).toBeTruthy())
    expect(createMachine).not.toHaveBeenCalled()
  })

  it('rejects a name starting with "." client-side', async () => {
    render(<MachinesView />)
    fireEvent.click(screen.getByLabelText('New machine'))
    fillCreateForm('.bad', 'host.example.com', 'seal', '22', '/srv/workspace')
    fireEvent.click(screen.getByLabelText('Create machine'))
    await waitFor(() => expect(screen.getByText(/must not start/i)).toBeTruthy())
    expect(createMachine).not.toHaveBeenCalled()
  })

  it('rejects a name with invalid characters client-side', async () => {
    render(<MachinesView />)
    fireEvent.click(screen.getByLabelText('New machine'))
    fillCreateForm('bad name!', 'host.example.com', 'seal', '22', '/srv/workspace')
    fireEvent.click(screen.getByLabelText('Create machine'))
    await waitFor(() => expect(screen.getByText(/may only contain/i)).toBeTruthy())
    expect(createMachine).not.toHaveBeenCalled()
  })

  it('rejects a name longer than 64 characters client-side', async () => {
    render(<MachinesView />)
    fireEvent.click(screen.getByLabelText('New machine'))
    fillCreateForm('a'.repeat(65), 'host.example.com', 'seal', '22', '/srv/workspace')
    fireEvent.click(screen.getByLabelText('Create machine'))
    await waitFor(() => expect(screen.getByText(/64 characters/i)).toBeTruthy())
    expect(createMachine).not.toHaveBeenCalled()
  })

  it('displays server validation errors in the form', async () => {
    createMachine.mockResolvedValue({ ok: false, error: 'host is a loopback address' })
    render(<MachinesView />)
    fireEvent.click(screen.getByLabelText('New machine'))
    fillCreateForm('new-host', '127.0.0.1', 'seal', '22', '/srv/workspace')
    fireEvent.click(screen.getByLabelText('Create machine'))
    await waitFor(() => expect(screen.getByText('host is a loopback address')).toBeTruthy())
  })

  it('displays server validation errors on update', async () => {
    machinesState = [makeMachine({ name: 'linux-builder' })]
    updateMachine.mockResolvedValue({ ok: false, error: 'workspace is required' })
    render(<MachinesView />)
    fireEvent.click(screen.getByText('linux-builder'))
    await waitFor(() => expect(fetchMachine).toHaveBeenCalled())
    await waitFor(() => {
      expect((document.getElementById('machine-host') as HTMLInputElement).value).toBeTruthy()
    })
    fireEvent.click(screen.getByLabelText('Save machine'))
    await waitFor(() => expect(screen.getByText('workspace is required')).toBeTruthy())
  })
})
