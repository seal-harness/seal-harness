import { arr, bool, nullable, num, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

export type StepStatus = 'ready' | 'pending' | 'blocked'

/** One step as the server reports it. `code` names its state in one fixed word ('' when not sent); `actions` names what the step offers now. */
export type SetupStep = { id: string; required: boolean; status: StepStatus; code: string; detail: string | null; actions: string[] }

/** Ollama's observed state; absent for other providers. */
export type Readiness = 'pending' | 'unknown' | 'not-installed' | 'not-running' | 'no-models' | 'no-fitting-model' | 'ready' | 'cloud'

export type ProviderCard = {
  id: string
  label: string
  configured: boolean
  isDefault: boolean
  default_model: string | null
  requires_base_url: boolean
  requires_name: boolean
  readiness: Readiness | null
  readiness_models: number | null
  /** The model a new session would use with it (its default model, else the built-in one); absent from older servers. */
  model?: string | null
  /** The address configured for it, when one is. */
  base_url?: string | null
}

export type SetupState = { required_complete: boolean; steps: SetupStep[]; providers: ProviderCard[] }

const READINESS: readonly Readiness[] = ['pending', 'unknown', 'not-installed', 'not-running', 'no-models', 'no-fitting-model', 'ready', 'cloud']

/** An unknown status counts as pending, so it can never make a step look done. */
const stepStatus: Decoder<StepStatus> = (v, at) => {
  const s = str(v, at)
  return s === 'ready' || s === 'blocked' ? s : 'pending'
}

/** An unknown readiness is dropped rather than shown with no words for it. */
const readiness: Decoder<Readiness | null> = (v) => (typeof v === 'string' && (READINESS as string[]).includes(v) ? (v as Readiness) : null)

const flag: Decoder<boolean> = (v) => v === true

const word: Decoder<string> = (v) => (typeof v === 'string' ? v : '')

const setupState: Decoder<SetupState> = obj({
  required_complete: bool,
  steps: arr(obj({ id: str, required: bool, status: stepStatus, code: word, detail: nullable(str), actions: arr(str) })),
  providers: arr(obj({
    id: str, label: str, configured: bool, isDefault: bool, default_model: nullable(str),
    requires_base_url: flag, requires_name: flag, readiness, readiness_models: nullable(num),
    model: nullable(str), base_url: nullable(str),
  })),
})

export const getSetup = (ports: Ports): Promise<Result<SetupState>> =>
  request(ports, { method: 'GET', path: '/api/setup' }, setupState)

export type VaultSpec =
  | { backend: 'local' }
  | { backend: 'resume' }
  | { backend: 'yubikey'; touch: boolean; pin: boolean }
  | { backend: 'user'; recipient: string; identity_path: string }

/** Making a key can wait for a hardware token, so it gets a longer deadline. */
const VAULT_DEADLINE_MS = 60_000

const anything: Decoder<unknown> = (v) => v

export const createVault = (ports: Ports, spec: VaultSpec): Promise<Result<unknown>> =>
  request(ports, { method: 'POST', path: '/api/setup/vault', body: spec }, anything, VAULT_DEADLINE_MS)

export const reopenVault = (ports: Ports): Promise<Result<unknown>> =>
  request(ports, { method: 'POST', path: '/api/setup/vault/reopen', body: {} }, anything, VAULT_DEADLINE_MS)

/** A key the operator already has: a path on this machine, or its text. */
export type RecoveryKeyInput = { identity_path: string } | { identity_text: string }

export const useExistingKey = (ports: Ports, input: RecoveryKeyInput): Promise<Result<unknown>> =>
  request(ports, { method: 'POST', path: '/api/setup/vault/use-key', body: input }, anything, VAULT_DEADLINE_MS)

/** Move the current vault file aside and make a fresh one under a new key. */
export const startOverVault = (ports: Ports, spec: VaultSpec): Promise<Result<unknown>> =>
  request(ports, { method: 'POST', path: '/api/setup/vault/start-over', body: spec }, anything, VAULT_DEADLINE_MS)

/** Start a new session for the first message. */
export const newSession = (ports: Ports): Promise<Result<{ session_id: string }>> =>
  request(ports, { method: 'POST', path: '/api/sessions/new', body: {} }, obj({ session_id: str }))
