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
export type MachineDetail = {
  name: string; host: string; user: string; port: number; workspace: string; isDefault: boolean; isLocal: boolean
  /** The configured key path. `null`: none set. `''`: Seal generates one. */
  key: string | null
  /** The PUBLIC half of a Seal-generated key, for pasting into authorized_keys. Never the private key. */
  keyPublic: string | null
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

const detail: Decoder<MachineDetail> = (v, at) => {
  const w = obj({
    name: str, host: str, user: str, port: num, workspace: str, is_default: bool, is_local: bool,
    key: nullable(str), key_public: nullable(str), os: nullable(str),
  })(v, at)
  return {
    name: w.name, host: w.host, user: w.user, port: w.port, workspace: w.workspace,
    isDefault: w.is_default, isLocal: w.is_local, key: w.key, keyPublic: w.key_public, os: w.os,
  }
}

/** What Seal takes to add a machine. Without a port it uses 22. */
export type NewMachineBody = {
  name: string; host: string; user: string; port?: number; workspace: string
  /** `''` asks Seal to generate a keypair. Omit for no key. */
  key?: string
  /** The passphrase for an encrypted `key`, asked for once at save time. */
  key_passphrase?: string
}

/** A change to a machine; a field left out keeps its stored value. */
export type MachinePatch = {
  host?: string; user?: string; port?: number; workspace?: string
  key?: string
  key_passphrase?: string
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

/** What a connection test found. `ok` means a command actually ran on the machine. */
export type ConnectionTest = { ok: boolean; os: string | null; error: string | null }

/**
 * Reach the machine and find out what it is running. Can take a while — the
 * gateway waits on ssh — so this gets a longer deadline than an ordinary call.
 */
/** What to reach, for a machine that has not been saved yet. */
export type TestMachineBody = Omit<NewMachineBody, 'name'>

export const testMachine = (ports: Ports, name: string, keyPassphrase?: string, body?: TestMachineBody): Promise<Result<ConnectionTest>> =>
  request(
    ports,
    { method: 'POST', path: `${path(name)}/test`, body: { ...body, ...(keyPassphrase ? { key_passphrase: keyPassphrase } : {}) } },
    (v, at) => {
      const w = obj({ ok: bool, os: nullable(str), error: nullable(str) })(v, at)
      return { ok: w.ok, os: w.os, error: w.error }
    },
    TEST_DEADLINE_MS,
  )

/** New sessions run on `name` when none is chosen. */
export const setDefaultMachine = (ports: Ports, name: string): Promise<Result<null>> =>
  request(ports, { method: 'PUT', path: '/api/machines/default', body: { name } }, () => null)
