/**
 * Small checked decoders for data from the gateway. A decoder either
 * returns a value of its type or throws `DecodeError`; callers treat a
 * throw as a damaged response and change nothing.
 */
export class DecodeError extends Error {}

export type Decoder<T> = (v: unknown, at?: string) => T

const fail = (at: string, want: string): never => { throw new DecodeError(`${at || 'value'}: expected ${want}`) }

export const str: Decoder<string> = (v, at = '') => (typeof v === 'string' ? v : fail(at, 'a string'))
export const num: Decoder<number> = (v, at = '') => (typeof v === 'number' && Number.isFinite(v) ? v : fail(at, 'a number'))
export const bool: Decoder<boolean> = (v, at = '') => (typeof v === 'boolean' ? v : fail(at, 'true or false'))

/** `null` or a missing value become `null`. */
export const nullable = <T>(d: Decoder<T>): Decoder<T | null> => (v, at) => (v === null || v === undefined ? null : d(v, at))

export const arr = <T>(d: Decoder<T>): Decoder<T[]> => (v, at = '') =>
  Array.isArray(v) ? v.map((x, i) => d(x, `${at}[${i}]`)) : fail(at, 'a list')

export const obj = <T>(fields: { [K in keyof T]: Decoder<T[K]> }): Decoder<T> => (v, at = '') => {
  if (typeof v !== 'object' || v === null || Array.isArray(v)) return fail(at, 'an object')
  const out = {} as T
  for (const k in fields) out[k] = fields[k]((v as Record<string, unknown>)[k], at ? `${at}.${k}` : k)
  return out
}
