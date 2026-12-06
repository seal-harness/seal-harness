import type { Ports } from '../ports'
import { num, obj, type Decoder } from '../decode'
import { request, type Result } from './client'

/** The context-warning threshold Seal enforces, as a whole percentage. */
export type ContextSettings = {
  /** The threshold IN EFFECT (an out-of-range value in the file shows as its default). */
  warnAtPercent: number
  defaults: { warnAtPercent: number }
  bounds: { warnAtPercent: { min: number; max: number } }
}

const contextSettings: Decoder<ContextSettings> = obj<ContextSettings>({
  warnAtPercent: num,
  defaults: obj({ warnAtPercent: num }),
  bounds: obj({ warnAtPercent: obj({ min: num, max: num }) }),
})

export const getContextSettings = (ports: Ports): Promise<Result<ContextSettings>> =>
  request(ports, { method: 'GET', path: '/api/settings/context' }, contextSettings)

/** Change the threshold: a number sets it, null puts it back to its default. */
export const putContextSettings = (ports: Ports, body: { warnAtPercent: number | null }): Promise<Result<ContextSettings>> =>
  request(ports, { method: 'PUT', path: '/api/settings/context', body }, contextSettings)
