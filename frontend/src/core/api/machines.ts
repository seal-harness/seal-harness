import { arr, bool, nullable, num, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { request, TEST_DEADLINE_MS, type Result } from './client'

/**
 * One machine as Seal lists it. `local` is this machine; it has no host,
 * user, port or workspace of its own. A machine Seal can't use has no
 * fields either, only the reason (`reason`).
 */
export type Machine = {
  name: string
  host: string | null
  user: string | null
  port: number | null
  workspace: string | null
  isDefault: boolean
  isLocal: boolean
  /** Whether sessions can run on it now. */
  selectable: boolean
  /** Why it can't be used; null when it can. */
  reason: string | null
  /** "host · user", or "this machine". */
  summary: string | null
}

/** Every machine, and the one new sessions use when none is chosen (null: none set). */
export type MachineList = { machines: Machine[]; defaultName: string | null }

/** A machine as stored, read one at a time: also for a machine Seal can't use, so it can be fixed. */
export type MachineAuth = 'key' | 'password'

export type MachineDetail = {
  name: string; host: string; user: string; port: number; workspace: string; isDefault: boolean; isLocal: boolean
  /** The configured key path. `null`: none set. `''`: Seal generates one. */
  key: string | null
  /** The PUBLIC half of a Seal-generated key, for pasting into authorized_keys. Never the private key. */
  keyPublic: string | null
  /** How this machine signs in. `null`/`key` is the historical key mode. */
  auth: MachineAuth | null
  /** The key file's public-key algorithm, for the ed25519 warning. */
  keyAlgorithm: string | null
  /** Whether a login password is stored (never the password itself). */
  passwordSet: boolean
  /** Whether the key file lives in Seal's own key directory. */
  keySealOwned: boolean
  /** The operating system Test connection discovered, such as `linux`. Null until a test has run. */
  os: string | null
}

const machine: Decoder<Machine> = (v, at) => {
  const w = obj({
    name: str, host: nullable(str), user: nullable(str), port: nullable(num), workspace: nullable(str),
    is_default: bool, is_local: bool, selectable: bool, reason: nullable(str), summary: nullable(str),
  })(v, at)
  return {
    name: w.name, host: w.host, user: w.user, port: w.port, workspace: w.workspace,
    isDefault: w.is_default, isLocal: w.is_local, selectable: w.selectable, reason: w.reason, summary: w.summary,
  }
}

const list: Decoder<MachineList> = (v, at) => {
  const w = obj({ machines: arr(machine), default: nullable(str) })(v, at)
  return { machines: w.machines, defaultName: w.default }
}

const withDefault = <T>(d: Decoder<T>, fallback: T): Decoder<T> => (v, at) => (v === undefined ? fallback : d(v, at))
/** Unknown or absent auth reads as the historical key mode. */
const authMode: Decoder<MachineAuth | null> = (v) => (v === 'password' ? 'password' : null)

const detail: Decoder<MachineDetail> = (v, at) => {
  const w = obj({
    name: str, host: str, user: str, port: num, workspace: str, is_default: bool, is_local: bool,
    key: nullable(str), key_public: nullable(str), os: nullable(str),
    auth: authMode, key_algorithm: nullable(str),
    password_set: withDefault(bool, false), key_seal_owned: withDefault(bool, false),
  })(v, at)
  return {
    name: w.name, host: w.host, user: w.user, port: w.port, workspace: w.workspace,
    isDefault: w.is_default, isLocal: w.is_local, key: w.key, keyPublic: w.key_public,
    auth: w.auth, keyAlgorithm: w.key_algorithm, passwordSet: w.password_set,
    keySealOwned: w.key_seal_owned, os: w.os,
  }
}

/** The authentication intent a save or test carries. */
export type AuthIntent = {
  auth?: 'key' | 'none' | 'generate' | 'password'
  key?: string
  pending_key?: string
  password?: string
}

/**
 * The passphrase for an encrypted key: either typed once, or the name of a
 * secret already in the vault. A secret is sent by name only; the gateway reads
 * its value, so the value never reaches the browser.
 */
export type KeyPassphraseSource =
  | { kind: 'passphrase'; value: string }
  | { kind: 'secret'; name: string }

export const passphraseFields = (source?: KeyPassphraseSource): { key_passphrase?: string; key_passphrase_secret?: string } =>
  source === undefined ? {}
    : source.kind === 'passphrase' ? { key_passphrase: source.value }
    : { key_passphrase_secret: source.name }

/** What Seal takes to add a machine. Without a port it uses 22. */
export type NewMachineBody = {
  name: string; host: string; user: string; port?: number; workspace: string
} & AuthIntent & {
  /** The passphrase for an encrypted `key`, asked for once at save time. */
  key_passphrase?: string
  /** Or the name of a vault secret to read the passphrase from. */
  key_passphrase_secret?: string
}

/** A change to a machine; a field left out keeps its stored value. */
export type MachinePatch = {
  host?: string; user?: string; port?: number; workspace?: string
} & AuthIntent & {
  key_passphrase?: string
  key_passphrase_secret?: string
}

const path = (name: string) => `/api/machines/${encodeURIComponent(name)}`

export const listMachines = (ports: Ports): Promise<Result<MachineList>> =>
  request(ports, { method: 'GET', path: '/api/machines' }, list)

export const getMachine = (ports: Ports, name: string): Promise<Result<MachineDetail>> =>
  request(ports, { method: 'GET', path: path(name) }, detail)

export const createMachine = (ports: Ports, body: NewMachineBody): Promise<Result<MachineDetail>> =>
  request(ports, { method: 'POST', path: '/api/machines', body }, detail)

export const updateMachine = (ports: Ports, name: string, patch: MachinePatch): Promise<Result<MachineDetail>> =>
  request(ports, { method: 'PUT', path: path(name), body: patch }, detail)

export const deleteMachine = (ports: Ports, name: string): Promise<Result<null>> =>
  request(ports, { method: 'DELETE', path: path(name) }, () => null)

/** A host key discovered by Test connection but not pinned yet. */
export type HostKeyInfo = { host: string; keyType: string; fingerprint: string }

/** What a connection test found. `ok` means a command actually ran on the machine. */
export type ConnectionTest = {
  ok: boolean; os: string | null; error: string | null
  /** Set when the host key is not pinned; the operator must confirm the fingerprint. */
  hostKey: HostKeyInfo | null
}

/**
 * Reach the machine and find out what it is running. Can take a while — the
 * gateway waits on ssh — so this gets a longer deadline than an ordinary call.
 */
/** What to reach, for a machine that has not been saved yet. */
export type TestMachineBody = Partial<Omit<NewMachineBody, 'name'>> & {
  /** The fingerprint the operator confirmed; pins it and retries the test. */
  confirm_host_key?: string
}

const hostKeyInfo: Decoder<HostKeyInfo | null> = (v, at) => {
  if (v === null || v === undefined) return null
  const w = obj({ host: str, key_type: str, fingerprint: str })(v, at)
  return { host: w.host, keyType: w.key_type, fingerprint: w.fingerprint }
}

export const testMachine = (ports: Ports, name: string, passphrase?: KeyPassphraseSource, body?: TestMachineBody): Promise<Result<ConnectionTest>> =>
  request(
    ports,
    { method: 'POST', path: `${path(name)}/test`, body: { ...body, ...passphraseFields(passphrase) } },
    (v, at) => {
      const w = obj({ ok: bool, os: nullable(str), error: nullable(str), host_key: hostKeyInfo })(v, at)
      return { ok: w.ok, os: w.os, error: w.error, hostKey: w.host_key }
    },
    TEST_DEADLINE_MS,
  )

/** A key Seal has minted but not yet saved. The token is client-held. */
export type PendingKey = { pendingKey: string; publicKey: string }

export const createPendingMachineKey = (ports: Ports, name: string): Promise<Result<PendingKey>> =>
  request(ports, { method: 'POST', path: `${path(name)}/key` }, (v, at) => {
    const w = obj({ pending_key: str, public_key: str })(v, at)
    return { pendingKey: w.pending_key, publicKey: w.public_key }
  })

export const discardPendingMachineKey = (ports: Ports, name: string, token: string): Promise<Result<null>> =>
  request(ports, { method: 'DELETE', path: `${path(name)}/key/${encodeURIComponent(token)}` }, () => null)

/** The algorithm of a key file on this machine, for the ed25519 warning. */
export const classifyMachineKey = (ports: Ports, key: string): Promise<Result<string | null>> =>
  request(ports, { method: 'POST', path: '/api/machines/key/classify', body: { key } }, (v, at) => {
    const w = obj({ key_algorithm: nullable(str) })(v, at)
    return w.key_algorithm
  })

/** New sessions run on `name` when none is chosen. */
export const setDefaultMachine = (ports: Ports, name: string): Promise<Result<null>> =>
  request(ports, { method: 'PUT', path: '/api/machines/default', body: { name } }, () => null)
