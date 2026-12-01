import { bool, nullable, num, obj, str, type Decoder } from '../decode'
import type { CreationOptionsJSON, RequestOptionsJSON } from '../auth/passkey'
import type { Ports } from '../ports'
import { request, type Result } from './client'

export type AccessState = 'unconfigured' | 'open' | 'passkey'

/** What `GET /api/auth/status` says about this browser and this gateway. */
export type AuthStatus = {
  state: AccessState
  authenticated: boolean
  /** The address passkeys are checked against, when one is set. */
  origin: string | null
  rp_id: string | null
  /** Passkeys the gateway can check at this address. */
  usable_credentials: number
  /** Where permission to add a passkey would come from right now. `none`
   *  means a link has to be made in the terminal first. */
  enrollment_via: string
  /** Some passkeys were registered for another address than the one they are checked at now. */
  rp_mismatch?: boolean
}

const accessState: Decoder<AccessState> = (v, at) => {
  const s = str(v, at)
  return s === 'open' || s === 'passkey' ? s : 'unconfigured'
}

const authStatus: Decoder<AuthStatus> = obj({
  state: accessState,
  authenticated: bool,
  origin: nullable(str),
  rp_id: nullable(str),
  usable_credentials: num,
  enrollment_via: str,
  rp_mismatch: (v) => v === true,
})

/** Options go to the browser verbatim; only the part we rely on is checked. */
function options<T>(): Decoder<T> {
  const check = obj({ challenge: str })
  return (v, at) => (check(v, at), v as T)
}

const anything: Decoder<unknown> = (v) => v

const TOKEN_HEADER = 'X-Seal-Enroll-Token'
const withToken = (token: string | null) => (token ? { headers: { [TOKEN_HEADER]: token } } : {})

const post = <T>(ports: Ports, path: string, decode: Decoder<T>, extra: { body?: unknown; token?: string | null } = {}) =>
  request(ports, { method: 'POST', path: `/api/auth/${path}`, body: extra.body, ...withToken(extra.token ?? null) }, decode)

export const getAuthStatus = (ports: Ports): Promise<Result<AuthStatus>> =>
  request(ports, { method: 'GET', path: '/api/auth/status' }, authStatus)

export const loginOptions = (ports: Ports): Promise<Result<RequestOptionsJSON>> =>
  post(ports, 'login/options', options<RequestOptionsJSON>())

export const loginVerify = (ports: Ports, body: unknown): Promise<Result<unknown>> =>
  post(ports, 'login/verify', anything, { body })

/** `bootstrap` registers the first passkey; `add` adds another one. */
export type RegisterTarget = 'bootstrap' | 'add'

export const registerOptions = (ports: Ports, token: string | null, target: RegisterTarget): Promise<Result<CreationOptionsJSON>> =>
  post(ports, target === 'add' ? 'credentials/options' : 'register/options', options<CreationOptionsJSON>(), { token })

export const registerVerify = (ports: Ports, body: unknown, token: string | null, target: RegisterTarget): Promise<Result<unknown>> =>
  post(ports, target === 'add' ? 'credentials/verify' : 'register/verify', anything, { body, token })

/** Prove an existing passkey before adding another. */
export const stepUpOptions = (ports: Ports): Promise<Result<RequestOptionsJSON>> =>
  post(ports, 'enroll/options', options<RequestOptionsJSON>())

export const stepUpVerify = (ports: Ports, body: Record<string, unknown>): Promise<Result<{ grant_token: string }>> =>
  post(ports, 'enroll/verify', obj({ grant_token: str }), { body: { ...body, grant: 'assertion' } })

/** Turn passkey protection off. Needs the link's token. */
export const waiveAccess = (ports: Ports, token: string | null): Promise<Result<unknown>> =>
  post(ports, 'waive', anything, { token })
