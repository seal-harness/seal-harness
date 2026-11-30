import { bool, nullable, num, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

export type NewProvider = { name: string; type?: 'openai-compatible'; api_key?: string; base_url?: string }

const anything: Decoder<unknown> = (v) => v

/** Save a provider; a key goes to the vault and is never sent back. */
export const saveProvider = (ports: Ports, p: NewProvider): Promise<Result<unknown>> =>
  request(ports, { method: 'POST', path: '/api/providers', body: p }, anything)

export const setDefaultProvider = (ports: Ports, name: string): Promise<Result<unknown>> =>
  request(ports, { method: 'PUT', path: '/api/providers/default', body: { provider: name } }, anything)

/** What a test proves: the stored key resolves and the model list was read. */
export type ProviderTest = { ok: boolean; error: string | null; models: number | null }

const providerTest: Decoder<ProviderTest> = obj({ ok: bool, error: nullable(str), models: nullable(num) })

const TEST_DEADLINE_MS = 30_000

export const testProvider = (ports: Ports, name: string): Promise<Result<ProviderTest>> =>
  request(ports, { method: 'POST', path: `/api/providers/${encodeURIComponent(name)}/test`, body: {} }, providerTest, TEST_DEADLINE_MS)
