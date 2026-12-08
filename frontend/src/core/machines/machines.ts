import type { Result } from '../api/client'
import {
  createMachine, deleteMachine, getMachine, listMachines, setDefaultMachine, testMachine as apiTestMachine, updateMachine,
  type ConnectionTest, type Machine, type MachineDetail, type MachinePatch, type NewMachineBody, type TestMachineBody,
} from '../api/machines'
import type { Ports } from '../ports'
import { createItemList } from '../settings/list'
import { createSelection } from '../settings/selection'

/**
 * The machine form as typed. The port is text so it can be left empty (22).
 *
 * `key` is the raw field: an absolute path, or `''` for "generate one". The
 * passphrase is never part of the form — it is asked for at the moment of
 * saving an encrypted key and sent once, so it does not linger in component
 * state or in a re-render.
 */
export type MachineForm = {
  name: string; host: string; user: string; port: string; workspace: string; key: string
  /**
   * The operator asked Seal to make a keypair. This is deliberately its own
   * field rather than "the key box is empty": an empty box means "no key", and
   * conflating the two loses the request the moment anyone routes the form
   * through a body builder that omits empty values.
   */
  generateKey?: boolean
  /**
   * Set only for the single save that answers a passphrase prompt. It is never
   * persisted into the form state by the editor, and it is stripped before the
   * comparison that decides whether anything changed.
   */
  keyPassphrase?: string
}

export const emptyMachineForm = (): MachineForm => ({ name: '', host: '', user: '', port: '', workspace: '', key: '' })

export function formOfMachine(d: MachineDetail): MachineForm {
  return {
    name: d.name, host: d.host, user: d.user, port: d.port ? String(d.port) : '', workspace: d.workspace,
    key: d.key ?? '',
  }
}

/** The names Seal keeps for itself: `local` is this machine, `default` names the default. */
const RESERVED = ['local', 'default']

/** Why a name can't be used for a new machine, or null. The same rules Seal applies. */
export function machineNameProblem(name: string, taken: readonly string[]): string | null {
  if (name === '') return 'Add a name.'
  if (name.length > 64) return 'A name has at most 64 characters.'
  if (!/^[A-Za-z0-9._-]+$/.test(name)) return 'A name uses only letters, digits, dots, dashes and underscores.'
  if (RESERVED.includes(name)) return `The name “${name}” is kept for Seal itself.`
  if (name.startsWith('-') || name.startsWith('.')) return 'A name can’t start with a dash or a dot.'
  if (taken.includes(name)) return `A machine called ${name} already exists.`
  return null
}

/** Why the host, user, port and workspace can't be saved, or null. */
export function machineFieldsProblem(f: MachineForm): string | null {
  if (!f.host.trim() || !f.user.trim() || !f.workspace.trim()) return 'Add a host, a user and a workspace.'
  const port = f.port.trim()
  if (port !== '' && !(/^\d+$/.test(port) && Number(port) >= 1 && Number(port) <= 65535)) return 'A port is a whole number from 1 to 65535.'
  return null
}

export function newMachineProblem(f: MachineForm, taken: readonly string[]): string | null {
  return machineNameProblem(f.name.trim(), taken) ?? machineFieldsProblem(f)
}

export function newMachineBody(f: MachineForm): NewMachineBody {
  const port = f.port.trim()
  return {
    name: f.name.trim(), host: f.host.trim(), user: f.user.trim(),
    ...(port ? { port: Number(port) } : {}), workspace: f.workspace.trim(),
    ...keyField(f),
  }
}

/**
 * The `key` field to send, or nothing when the machine has no key. An explicit
 * empty string is how Seal is asked to generate one, so it must survive a body
 * builder that otherwise omits empty values — which is exactly the bug this
 * function exists to prevent.
 */
function keyField(f: MachineForm): { key?: string } {
  if (f.generateKey) return { key: '' }
  const key = f.key.trim()
  return key ? { key } : {}
}

/** The change to send. An empty port is left out, so Seal keeps the stored one, as today's app does. */
export function machinePatch(f: MachineForm): MachinePatch {
  const port = f.port.trim()
  return {
    host: f.host.trim(), user: f.user.trim(),
    ...(port ? { port: Number(port) } : {}), workspace: f.workspace.trim(),
    ...keyField(f),
  }
}

/** Whether the form says something other than the stored machine. An empty port keeps the stored one, so it is no change. */
export function machineChanged(d: MachineDetail, f: MachineForm): boolean {
  const b = machinePatch(f)
  // Asking Seal to make a key is a change even when no key is stored and the box
  // is empty: "no key" and "make one" both look like an empty path, so the flag
  // has to be consulted directly or the Save button never enables.
  if (f.generateKey) return true
  return d.host !== b.host || d.user !== b.user || (b.port !== undefined && b.port !== d.port)
    || d.workspace !== b.workspace || (d.key ?? '') !== (b.key ?? '')
}

/** Machines by name, as today's app lists them. */
export function sortMachines(ms: readonly Machine[]): Machine[] {
  return [...ms].sort((a, b) => a.name.localeCompare(b.name))
}

/**
 * The machines with the one new sessions use marked. With no default
 * stored, Seal runs new sessions on `local` (and stores a choice of
 * `local` as none), so `local` is shown as the default then.
 */
export function withLocalDefault(ms: readonly Machine[], defaultName: string | null): Machine[] {
  if (defaultName !== null || ms.some((m) => m.isDefault)) return [...ms]
  return ms.map((m) => (m.isLocal && m.selectable ? { ...m, isDefault: true } : m))
}

/**
 * The Machines page: the list, the chosen machine, and the changes to them.
 * After a change, or a change with no answer, the list is loaded again.
 */
export function createMachinesPage(ports: Ports) {
  const list = createItemList(async () => {
    const r = await listMachines(ports)
    return r.ok ? { ok: true as const, value: sortMachines(withLocalDefault(r.value.machines, r.value.defaultName)) } : r
  }, (m: Machine) => m.name)
  const selection = createSelection(ports.tabStore, 'machines')
  const names = () => (list.get().data ?? []).map((m) => m.name)
  const after = async <T>(r: Result<T>) => {
    if (r.ok || r.error.kind === 'unknown') await list.reload()
    return r
  }
  const refused = (message: string) => ({ ok: false as const, error: { kind: 'refused' as const, message } })
  return {
    list,
    selection,
    /** The machine as stored, for its form. */
    detail: (name: string) => getMachine(ports, name),
    async create(f: MachineForm): Promise<Result<MachineDetail>> {
      const problem = newMachineProblem(f, names())
      if (problem) return refused(problem)
      const r = await after(await createMachine(ports, newMachineBody(f)))
      if (r.ok) selection.choose({ kind: 'item', id: r.value.name })
      return r
    },
    async save(name: string, f: MachineForm, keyPassphrase?: string): Promise<Result<MachineDetail>> {
      const problem = machineFieldsProblem(f)
      if (problem) return refused(problem)
      const patch = machinePatch(f)
      // Sent only when the operator supplied one, which happens when Seal
      // refused the save because an encrypted key needs it.
      return after(await updateMachine(ports, name, keyPassphrase ? { ...patch, key_passphrase: keyPassphrase } : patch))
    },
    async remove(name: string): Promise<Result<null>> {
      const r = await after(await deleteMachine(ports, name))
      if (r.ok) selection.choose({ kind: 'none' })
      return r
    },
    makeDefault: async (name: string): Promise<Result<null>> => after(await setDefaultMachine(ports, name)),
    /**
     * Reach the machine and learn what it is running. The result is reported to
     * the caller rather than stored: a test is evidence for a decision the
     * person is making right now, not a durable fact about the page. The
     * discovered OS *is* stored, by the gateway, on the machine.
     */
    async test(name: string, keyPassphrase?: string, body?: TestMachineBody): Promise<Result<ConnectionTest>> {
      const r = await apiTestMachine(ports, name, keyPassphrase, body)
      // A test can change the recorded OS, so re-read the list either way.
      await list.reload()
      return r
    },
  }
}

export type MachinesPage = ReturnType<typeof createMachinesPage>
