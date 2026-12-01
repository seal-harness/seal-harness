import { arr, bool, nullable, num, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'
import type { Readiness } from './setup'

export type NewProvider = {
  name: string
  type?: 'openai-compatible'
  api_key?: string
  base_url?: string
  default_model?: string
  models?: string[]
}

const anything: Decoder<unknown> = (v) => v

/** Save a provider; a key goes to the vault and is never sent back. */
export const saveProvider = (ports: Ports, p: NewProvider): Promise<Result<unknown>> =>
  request(ports, { method: 'POST', path: '/api/providers', body: p }, anything)

/** Make a provider the one new sessions use. */
/** Make `name` the provider for new sessions; null clears it, so new sessions have none until one is chosen. */
export const setDefaultProvider = (ports: Ports, name: string | null): Promise<Result<unknown>> =>
  request(ports, { method: 'PUT', path: '/api/providers/default', body: { provider: name } }, anything)

/**
 * What a test proves: the stored key resolves and the model list was read.
 * A failure carries only the gateway's cause code; its own text is not kept,
 * so nothing the provider said can reach the page.
 */
export type ProviderTest = {
  ok: boolean
  cause: string | null
  models: number | null
  /** The provider was really asked; without it a pass proves nothing about the key. Absent reads as not asked. */
  verified: boolean
  latencyMs: number | null
  /** The names the provider listed, in its order; empty unless it was really asked. */
  modelNames: string[]
}

const providerTest: Decoder<ProviderTest> = obj({
  ok: bool, cause: nullable(str), models: nullable(num), verified: (v) => v === true, latencyMs: nullable(num),
  modelNames: (v, at) => (v === null || v === undefined ? [] : arr(str)(v, at)),
})

const TEST_DEADLINE_MS = 30_000

const path = (name: string) => `/api/providers/${encodeURIComponent(name)}`

export const testProvider = (ports: Ports, name: string): Promise<Result<ProviderTest>> =>
  request(ports, { method: 'POST', path: `${path(name)}/test`, body: {} }, providerTest, TEST_DEADLINE_MS)

/**
 * Where a provider's sign-in stands, as the gateway reads the vault:
 * a key or sign-in is stored, none is needed, none is stored, or the vault
 * is locked so it can't tell.
 */
export type ProviderAuth = 'api-key' | 'oauth' | 'keyless' | 'none' | 'vault-locked'

/** One provider as the settings page sees it. A key is never part of it. */
export type Provider = {
  name: string
  /** The kind of provider: a built-in name, or `openai-compatible`. */
  type: string
  isDefault: boolean
  defaultModel: string | null
  models: string[]
  baseUrl: string | null
  auth: ProviderAuth
  requiresBaseUrl: boolean
  requiresName: boolean
  readiness: Readiness | null
  readinessModels: number | null
  /** The model names the provider itself last listed to Seal; empty when it never has since Seal started. */
  listedModels: string[]
  /** When that list was fetched (ISO time), or null. */
  listedAt: string | null
}

const AUTH: readonly ProviderAuth[] = ['api-key', 'oauth', 'keyless', 'none', 'vault-locked']
const READINESS: readonly Readiness[] = ['pending', 'unknown', 'not-installed', 'not-running', 'no-models', 'no-fitting-model', 'ready', 'cloud']

/** An unknown sign-in state counts as none, so it never looks set up. */
const auth: Decoder<ProviderAuth> = (v) => ((AUTH as unknown[]).includes(v) ? (v as ProviderAuth) : 'none')
const readiness: Decoder<Readiness | null> = (v) => ((READINESS as unknown[]).includes(v) ? (v as Readiness) : null)
const flag: Decoder<boolean> = (v) => v === true
const strings: Decoder<string[]> = (v, at) => (v === null || v === undefined ? [] : arr(str)(v, at))

const wire = obj({
  name: str,
  type: nullable(str),
  isDefault: flag,
  defaultModel: nullable(str),
  models: strings,
  baseUrl: nullable(str),
  authStatus: auth,
  requiresBaseUrl: flag,
  requiresName: flag,
  readiness,
  readinessModels: nullable(num),
  listedModels: strings,
  listedAt: nullable(str),
})

export const provider: Decoder<Provider> = (v, at) => {
  const w = wire(v, at)
  return {
    name: w.name, type: w.type ?? w.name, isDefault: w.isDefault, defaultModel: w.defaultModel,
    models: w.models, baseUrl: w.baseUrl, auth: w.authStatus, requiresBaseUrl: w.requiresBaseUrl,
    requiresName: w.requiresName, readiness: w.readiness, readinessModels: w.readinessModels,
    listedModels: w.listedModels, listedAt: w.listedAt,
  }
}

/** Every provider Seal knows, set up or not. */
export const listProviders = (ports: Ports): Promise<Result<Provider[]>> =>
  request(ports, { method: 'GET', path: '/api/providers/all' }, arr(provider))

/** Create a provider and get it back as stored. */
export const createProvider = (ports: Ports, p: NewProvider): Promise<Result<Provider>> =>
  request(ports, { method: 'POST', path: '/api/providers', body: p }, provider)

/** What a save changes. A field left out stays as it is; a key is sent only when typed. */
export type ProviderChange = { api_key?: string; base_url?: string; default_model?: string; models?: string[] }

export const updateProvider = (ports: Ports, name: string, change: ProviderChange): Promise<Result<Provider>> =>
  request(ports, { method: 'PUT', path: path(name), body: change }, provider)

/** Remove a provider's stored key. The gateway changes nothing when the key can't be removed. */
export const removeProvider = (ports: Ports, name: string): Promise<Result<null>> =>
  request(ports, { method: 'DELETE', path: path(name) }, () => null)
