import type { Result } from '../api/client'
import {
  classifyMachineKey, createMachine, createPendingMachineKey, deleteMachine, discardPendingMachineKey,
  getMachine, listMachines, passphraseFields, setDefaultMachine, testMachine as apiTestMachine, updateMachine,
  type AuthIntent, type ConnectionTest, type KeyPassphraseSource, type Machine, type MachineDetail, type MachinePatch,
  type NewMachineBody, type PendingKey, type TestMachineBody,
} from '../api/machines'
import { listSecretNames } from '../api/secrets'
import type { Ports } from '../ports'
import { createStore } from '../store'
import { createItemList } from '../settings/list'
import { createSelection } from '../settings/selection'

/** The three ways a machine can sign in. */
export type AuthMode = 'key' | 'generate' | 'password'

/** A key Seal minted but has not saved. The token is client-held. */
export type PendingKeyState = { token: string; publicKey: string }

/**
 * The machine form as typed. The port is text so it can be left empty (22).
 *
 * `auth` is the selected tab. `key` is the Existing key path; `pendingKey` is
 * the not-yet-saved result of Create key; `password` is a replacement only and
 * is cleared when the Password tab is left. The passphrase is asked for at the
 * moment of saving an encrypted key and sent once, so it does not linger.
 */
export type MachineForm = {
  name: string; host: string; user: string; port: string; workspace: string
  auth: AuthMode
  key: string
  /** The stored key is one Seal made (under machineKeysDir). From detail. */
  keySealOwned: boolean
  /** The path's/stored key's algorithm, for the ed25519 warning. */
  keyAlgorithm: string | null
  pendingKey: PendingKeyState | null
  password: string
  /** Incremented on every password edit; part of the Test probe, never sent. */
  passwordRevision: number
  /** True only when the operator pressed "Use no key" on an existing machine. */
  clearKey: boolean
  /** Set only for the single save that answers a passphrase prompt: typed once, or an existing vault secret. */
  keyPassphrase?: KeyPassphraseSource
}

export const emptyMachineForm = (): MachineForm => ({
  name: '', host: '', user: '', port: '', workspace: '',
  auth: 'key', key: '', keySealOwned: false, keyAlgorithm: null, pendingKey: null,
  password: '', passwordRevision: 0, clearKey: false,
})

export function formOfMachine(d: MachineDetail): MachineForm {
  return {
    name: d.name, host: d.host, user: d.user, port: d.port ? String(d.port) : '', workspace: d.workspace,
    auth: d.auth === 'password' ? 'password' : 'key',
    key: d.key ?? '', keySealOwned: d.keySealOwned, keyAlgorithm: d.keyAlgorithm,
    pendingKey: null, password: '', passwordRevision: 0, clearKey: false,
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

/**
 * Why the selected authentication tab can't be saved or tested, or null.
 * `passwordSet` is the stored fact, so a key→password switch with no typed
 * value and no stored password cannot save an unusable machine.
 */
export function machineAuthProblem(f: MachineForm, passwordSet: boolean): string | null {
  if (f.auth === 'password' && !passwordSet && f.password === '') return 'Enter a password.'
  if (f.auth === 'generate' && f.pendingKey === null) return 'Press Create key first.'
  return null
}

export function newMachineProblem(f: MachineForm, taken: readonly string[]): string | null {
  return machineNameProblem(f.name.trim(), taken) ?? machineFieldsProblem(f) ?? machineAuthProblem(f, false)
}

/**
 * The authentication intent to send. An auth-bearing request is what changes
 * the server's meaning of an empty key field, so every save carries one.
 */
export function authField(f: MachineForm): AuthIntent {
  if (f.clearKey) return { auth: 'none' }
  if (f.auth === 'password') {
    return f.password !== '' ? { auth: 'password', password: f.password } : { auth: 'password' }
  }
  if (f.auth === 'generate') {
    return f.pendingKey ? { auth: 'generate', pending_key: f.pendingKey.token } : { auth: 'generate' }
  }
  const key = f.key.trim()
  return key ? { auth: 'key', key } : { auth: 'key' }
}

export function newMachineBody(f: MachineForm): NewMachineBody {
  const port = f.port.trim()
  return {
    name: f.name.trim(), host: f.host.trim(), user: f.user.trim(),
    ...(port ? { port: Number(port) } : {}), workspace: f.workspace.trim(),
    ...authField(f), ...passphraseFields(f.keyPassphrase),
  }
}

/** The one reason both editors give for a Save that needs a connection test. */
export const MUST_TEST = 'Test the connection first: Seal will only save a machine it can reach.'

/** The unsaved probe for an existing machine: workspace/default are not tested. */
export function editorTestBody(f: MachineForm): TestMachineBody {
  const port = f.port.trim()
  return {
    host: f.host.trim(), user: f.user.trim(),
    ...(port ? { port: Number(port) } : {}),
    ...authField(f),
  }
}

/** The change to send. An empty port is left out, so Seal keeps the stored one. */
export function machinePatch(f: MachineForm): MachinePatch {
  const port = f.port.trim()
  return {
    host: f.host.trim(), user: f.user.trim(),
    ...(port ? { port: Number(port) } : {}), workspace: f.workspace.trim(),
    ...authField(f), ...passphraseFields(f.keyPassphrase),
  }
}

/** Whether the form says something other than the stored machine. */
export function machineChanged(d: MachineDetail, f: MachineForm): boolean {
  // "Use no key" is an intent of its own: the stored key path may look
  // unchanged while the operator has asked to clear it.
  if (f.clearKey) return true
  const storedAuth: AuthMode = d.auth === 'password' ? 'password' : 'key'
  if (f.auth !== storedAuth) return true
  if (f.auth === 'password') return f.password !== ''
  if (f.pendingKey !== null) return true
  const port = f.port.trim()
  return d.host !== f.host.trim() || d.user !== f.user.trim()
    || (port !== '' && Number(port) !== d.port)
    || d.workspace !== f.workspace.trim()
    || (d.key ?? '').trim() !== f.key.trim()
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
 * The creation half of the Machines page: create/test/pending-key/classify with
 * NO UI selection state. The setup wizard composes this (it has no machine
 * selection of its own) and `createMachinesPage` composes it with the selection
 * Settings keeps.
 *
 * `reload` is the caller's machine-list reload, called after a create or a
 * test (a test can record an OS). It is `() => Promise<void>` so the wizard can
 * pass its own list's reload.
 */
export function createMachineWriter(ports: Ports, reload: () => Promise<void>) {
  const refused = (message: string) => ({ ok: false as const, error: { kind: 'refused' as const, message } })
  const after = async <T>(r: Result<T>) => {
    if (r.ok || r.error.kind === 'unknown') await reload()
    return r
  }
  return {
    /**
     * Create a machine. `taken` is the names already in use, so a duplicate is
     * refused BEFORE anything is sent.
     */
    async create(f: MachineForm, taken: readonly string[]): Promise<Result<MachineDetail>> {
      const problem = newMachineProblem(f, taken)
      if (problem) return refused(problem)
      return after(await createMachine(ports, newMachineBody(f)))
    },
    /** Mint a pending key. Nothing about the stored machine changes yet. */
    createPendingKey: async (name: string): Promise<Result<PendingKey>> =>
      createPendingMachineKey(ports, name),
    /** Throw away a pending key the operator abandoned or replaced. */
    discardPendingKey: async (name: string, token: string): Promise<Result<null>> =>
      discardPendingMachineKey(ports, name, token),
    /** The algorithm of a typed key path, for the ed25519 warning. */
    classifyKey: (key: string): Promise<Result<string | null>> => classifyMachineKey(ports, key),
    /** Reach the machine and learn what it is running (see MachinesPage.test). */
    async test(name: string, passphrase?: KeyPassphraseSource, body?: TestMachineBody): Promise<Result<ConnectionTest>> {
      const r = await apiTestMachine(ports, name, passphrase, body)
      // A test can change the recorded OS, so re-read the list either way.
      await reload()
      return r
    },
  }
}

export type MachineWriter = ReturnType<typeof createMachineWriter>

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
  // The names of stored secrets, offered when an encrypted key asks for its
  // passphrase. Read once, when asked; values are never returned.
  const secretNames = createStore<string[]>([])
  let secretsAsked = false
  const names = () => (list.get().data ?? []).map((m) => m.name)
  const after = async <T>(r: Result<T>) => {
    if (r.ok || r.error.kind === 'unknown') await list.reload()
    return r
  }
  const refused = (message: string) => ({ ok: false as const, error: { kind: 'refused' as const, message } })
  const writer = createMachineWriter(ports, () => list.reload())
  return {
    list,
    selection,
    secretNames,
    /** Read the names of stored secrets. None are offered when the vault can't be read. */
    loadSecretNames() {
      if (secretsAsked) return
      secretsAsked = true
      void listSecretNames(ports).then((r) => {
        if (r.ok) secretNames.set(r.value)
        else secretsAsked = false
      })
    },
    /** The machine as stored, for its form. */
    detail: (name: string) => getMachine(ports, name),
    async create(f: MachineForm): Promise<Result<MachineDetail>> {
      const r = await writer.create(f, names())
      if (r.ok) selection.choose({ kind: 'item', id: r.value.name })
      return r
    },
    async save(name: string, f: MachineForm): Promise<Result<MachineDetail>> {
      const problem = machineFieldsProblem(f)
      if (problem) return refused(problem)
      // The patch carries the one-shot passphrase answer, when there is one:
      // typed once, or the name of a secret the gateway reads.
      return after(await updateMachine(ports, name, machinePatch(f)))
    },
    async remove(name: string): Promise<Result<null>> {
      const r = await after(await deleteMachine(ports, name))
      if (r.ok) selection.choose({ kind: 'none' })
      return r
    },
    makeDefault: async (name: string): Promise<Result<null>> => after(await setDefaultMachine(ports, name)),
    createPendingKey: writer.createPendingKey,
    discardPendingKey: writer.discardPendingKey,
    classifyKey: writer.classifyKey,
    test: writer.test,
  }
}

export type MachinesPage = ReturnType<typeof createMachinesPage>
