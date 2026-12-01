import { arr, bool, nullable, num, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

/** One registered passkey. `current` says it works at this gateway's address. */
export type Passkey = {
  id: string
  label: string
  createdAt: string | null
  signCount: number
  rpId: string
  /** How it was added, as Seal records it (`cli_token`, `ui_token`, …), or null. */
  addedVia: string | null
  current: boolean
}

const text: Decoder<string> = (v) => (typeof v === 'string' ? v : '')

const passkey: Decoder<Passkey> = (v, at) => {
  const w = obj({ id: str, label: text, created_at: nullable(str), sign_count: nullable(num), rp_id: text, added_via: nullable(str), current: bool })(v, at)
  return { id: w.id, label: w.label, createdAt: w.created_at, signCount: w.sign_count ?? 0, rpId: w.rp_id, addedVia: w.added_via, current: w.current }
}

export const listPasskeys = (ports: Ports): Promise<Result<Passkey[]>> =>
  request(ports, { method: 'GET', path: '/api/auth/credentials' }, arr(passkey))

export const renamePasskey = (ports: Ports, id: string, label: string): Promise<Result<{ label: string }>> =>
  request(ports, { method: 'PUT', path: `/api/auth/credentials/${encodeURIComponent(id)}`, body: { label } }, obj({ label: str }))

/** Remove one passkey. Seal refuses (`last_credential`) to remove the last one that signs in here. */
export const removePasskey = (ports: Ports, id: string): Promise<Result<unknown>> =>
  request(ports, { method: 'DELETE', path: `/api/auth/credentials/${encodeURIComponent(id)}` }, (v) => v)

/** End this browser's sign-in. */
export const signOut = (ports: Ports): Promise<Result<unknown>> =>
  request(ports, { method: 'POST', path: '/api/auth/logout', body: {} }, (v) => v)

/** A one-time link for adding a passkey on another device. The link carries a secret; it is shown, never stored. */
export type EnrolLink = { url: string | null; token: string; expiresAt: string | null }

/**
 * Trade a passkey confirmation for a one-time link. `replace` makes a new
 * link even when one made earlier is still waiting; that one stops working.
 */
export const makeEnrolLink = (ports: Ports, assertion: Record<string, string>, replace: boolean): Promise<Result<EnrolLink>> =>
  request(ports, {
    method: 'POST', path: '/api/auth/enroll/verify', body: { ...assertion, grant: 'portable', force: replace },
  }, (v, at) => {
    const w = obj({ grant_token: str, grant_expires_at: nullable(str), enroll_url: nullable(str) })(v, at)
    return { url: w.enroll_url, token: w.grant_token, expiresAt: w.grant_expires_at }
  })
