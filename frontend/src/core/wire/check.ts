/** Small checks shared by the wire decoders. */

export type Decoded<T> = { ok: true; value: T } | { ok: false; error: string }

export type Obj = Record<string, unknown>

export const ok = <T>(value: T): Decoded<T> => ({ ok: true, value })
export const fail = <T>(error: string): Decoded<T> => ({ ok: false, error })

export function isObj(v: unknown): v is Obj {
  return typeof v === 'object' && v !== null && !Array.isArray(v)
}

/** A string or null; a missing field reads as null. `undefined` means wrong type. */
export function strOrNull(v: unknown): string | null | undefined {
  if (v === undefined || v === null) return null
  return typeof v === 'string' ? v : undefined
}

export function isNonEmptyString(v: unknown): v is string {
  return typeof v === 'string' && v.length > 0
}
