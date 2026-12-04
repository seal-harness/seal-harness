import { arr, nullable, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import type { HealthOverall } from '../wire/stream'
import { request, type Result } from './client'

export type CheckStatus = 'ok' | 'attention' | 'failed' | 'not_checked' | 'unknown' | 'not_applicable'

/** One check: a fixed code, and counts and times in `data`. */
export type HealthCheck = {
  id: string
  status: CheckStatus
  code: string
  checkedAt: string | null
  data: Record<string, unknown>
}

export type HealthChecks = { overall: HealthOverall; reasons: string[]; checks: HealthCheck[] }

const STATUSES: readonly CheckStatus[] = ['ok', 'attention', 'failed', 'not_checked', 'unknown', 'not_applicable']

/** A status this app doesn't know reads as `unknown`, never as working. */
const status: Decoder<CheckStatus> = (v) => STATUSES.find((s) => s === v) ?? 'unknown'
const overall: Decoder<HealthOverall> = (v) => (v === 'ok' || v === 'attention' ? v : 'unknown')
const data: Decoder<Record<string, unknown>> = (v) =>
  typeof v === 'object' && v !== null && !Array.isArray(v) ? (v as Record<string, unknown>) : {}

const checks: Decoder<HealthChecks> = obj({
  overall,
  reasons: arr(str),
  checks: arr(obj({ id: str, status, code: str, checkedAt: nullable(str), data })),
})

/** Reads what the gateway already knows; nothing is run. */
export const getHealthChecks = (ports: Ports): Promise<Result<HealthChecks>> =>
  request(ports, { method: 'GET', path: '/api/health/checks' }, checks)

/**
 * What this server offers, by name (e.g. `repo-signin-safe`). A server
 * that doesn't send the list offers none of the named features.
 */
export const getFeatures = (ports: Ports): Promise<Result<string[]>> =>
  request(ports, { method: 'GET', path: '/api/health' }, (v, at) => obj({ features: nullable(arr(str)) })(v, at).features ?? [])
