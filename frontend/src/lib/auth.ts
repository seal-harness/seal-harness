/**
 * Passkey access control — the client half.
 *
 * Everything here is deliberately small and dependency-free: the WebAuthn
 * options and credential JSON go to `navigator.credentials` verbatim (that is
 * why they stay camelCase, unlike the rest of the API), and every failure is
 * surfaced as a `{ code, error }` pair so the UI can branch on `code` rather
 * than on prose.
 */

import {
  assertionBody,
  attestationBody,
  b64urlToBytes,
  bytesToB64url,
  ceremonyCode,
  ceremonyMessage,
  normaliseToken,
  toCreationOptions,
  toRequestOptions,
  type CreationOptionsJSON,
  type RequestOptionsJSON,
} from '../core/auth/passkey'

// Moved to core/auth/passkey; re-exported for today's app.
export { b64urlToBytes, bytesToB64url, ceremonyCode, normaliseToken }

export type AccessState = 'unconfigured' | 'open' | 'passkey'

export interface AuthStatus {
  state: AccessState
  authenticated: boolean
  origin: string | null
  rp_id: string | null
  rp_mismatch: boolean
  setup_required: boolean
  credentials: number
  /** Where enrollment authority would come from right now (design §8.3). A
   *  timing signal, not a predicate: `none` means "ask the operator to mint a
   *  token, then check again". */
  enrollment_via: 'cli_token' | 'cli_window' | 'ui_token' | 'assertion' | 'none'
  usable_credentials: number
  orphaned_credentials: number
}

/** What `added_via` renders as, per design §13.8. */
export function addedViaCopy(addedVia: string | null | undefined): string {
  switch (addedVia) {
    case 'cli_token':
      return 'added from the terminal'
    case 'cli_window':
      return 'added with an enrollment window'
    case 'assertion':
      return 'confirmed with an existing passkey'
    case 'ui_token':
      return 'added from another device'
    case 'legacy':
      return 'migrated'
    default:
      return 'added'
  }
}

export interface CredentialInfo {
  id: string
  label: string
  created_at: string
  sign_count: number
  rp_id: string
  current: boolean
  /** How it was added (design §13.8): rendered as human copy, never raw. */
  added_via?: string | null
}

export type AuthResult<T = unknown> =
  | { ok: true; data: T }
  | { ok: false; code: string; error: string }

const ENROLL_TOKEN_KEY = 'seal.enroll-token'

// ── Setup code plumbing ──────────────────────────────────────────────────

/** Read `#enroll=<token>` from the URL and strip it, so the token never ends up
 *  in history, a screenshot or a copied link. Accepts a bare token or a pasted
 *  full URL (its hash is used). Falls back to a previously stored token: a
 *  reload before enrolling must not force retyping 32 characters. */
export function readEnrollTokenFromHash(): string | null {
  if (typeof window === 'undefined') return null
  const hash = window.location.hash
  const m = hash.match(/^#enroll=(.+)$/)
  if (m) {
    const token = normaliseToken(decodeURIComponent(m[1] ?? ''))
    window.history.replaceState(null, '', window.location.pathname + window.location.search)
    if (token) {
      storeEnrollToken(token)
      return token
    }
  }
  return getStoredEnrollToken()
}

export function storeEnrollToken(token: string): void {
  try {
    window.sessionStorage.setItem(ENROLL_TOKEN_KEY, token)
  } catch {
    /* sessionStorage can be unavailable (privacy mode); the token still works
       for this page's lifetime via component state. */
  }
}

export function getStoredEnrollToken(): string | null {
  try {
    return window.sessionStorage.getItem(ENROLL_TOKEN_KEY)
  } catch {
    return null
  }
}

export function clearEnrollToken(): void {
  try {
    window.sessionStorage.removeItem(ENROLL_TOKEN_KEY)
  } catch {
    /* ignore */
  }
}

// ── Environment checks ───────────────────────────────────────────────────

/** WebAuthn requires a secure context: https, or http on localhost. */
export function isSecureContextOk(): boolean {
  if (typeof window === 'undefined') return false
  return window.isSecureContext === true
}

export function hasWebAuthn(): boolean {
  return typeof window !== 'undefined' && typeof window.PublicKeyCredential !== 'undefined'
}

// ── HTTP ─────────────────────────────────────────────────────────────────

async function authRequest<T>(
  path: string,
  init: { method?: string; body?: unknown; enrollToken?: string | null } = {},
): Promise<AuthResult<T>> {
  const headers: Record<string, string> = { 'Content-Type': 'application/json' }
  if (init.enrollToken) headers['X-Seal-Enroll-Token'] = init.enrollToken
  let res: Response
  try {
    res = await fetch(`/api/auth/${path}`, {
      method: init.method ?? 'POST',
      headers,
      body: init.body === undefined ? undefined : JSON.stringify(init.body),
      credentials: 'same-origin',
    })
  } catch (e) {
    return { ok: false, code: 'network', error: e instanceof Error ? e.message : 'request failed' }
  }
  let parsed: unknown = null
  try {
    parsed = await res.json()
  } catch {
    parsed = null
  }
  if (!res.ok) {
    const err = parsed as { code?: string; error?: string } | null
    return {
      ok: false,
      code: err?.code ?? `http_${res.status}`,
      error: err?.error ?? `request failed (${res.status})`,
    }
  }
  return { ok: true, data: parsed as T }
}

export function fetchAuthStatus(): Promise<AuthResult<AuthStatus>> {
  return authRequest<AuthStatus>('status', { method: 'GET' })
}

// ── Ceremonies ───────────────────────────────────────────────────────────

export interface CeremonyFailure {
  code: string
  error: string
}

/**
 * `navigator.credentials.create()` — enroll a passkey.
 * Returns the JSON body for `/api/auth/register/verify`.
 */
export async function createPasskey(
  enrollToken: string | null,
  target: 'bootstrap' | 'add' = 'bootstrap',
): Promise<AuthResult<unknown>> {
  const options = await authRequest<CreationOptionsJSON>(
    target === 'add' ? 'credentials/options' : 'register/options',
    { enrollToken },
  )
  if (!options.ok) return options

  const opts = options.data
  let cred: Credential | null
  try {
    cred = await navigator.credentials.create({ publicKey: toCreationOptions(opts) })
  } catch (e) {
    return { ok: false, code: ceremonyCode(e), error: ceremonyMessage(e) }
  }
  if (!(cred instanceof PublicKeyCredential)) {
    return { ok: false, code: 'ceremony_failed', error: 'no credential was returned' }
  }
  return { ok: true, data: attestationBody(cred.rawId, cred.response as AuthenticatorAttestationResponse) }
}

/**
 * `navigator.credentials.get()` — sign in.
 * Returns the JSON body for `/api/auth/login/verify`.
 */
export async function getPasskey(): Promise<AuthResult<unknown>> {
  const options = await authRequest<RequestOptionsJSON>(
    'login/options',
    {},
  )
  if (!options.ok) return options

  const opts = options.data
  let cred: Credential | null
  try {
    cred = await navigator.credentials.get({ publicKey: toRequestOptions(opts) })
  } catch (e) {
    return { ok: false, code: ceremonyCode(e), error: ceremonyMessage(e) }
  }
  if (!(cred instanceof PublicKeyCredential)) {
    return { ok: false, code: 'ceremony_failed', error: 'no credential was returned' }
  }
  return { ok: true, data: assertionBody(cred.rawId, cred.response as AuthenticatorAssertionResponse) }
}

// ── Endpoint convenience wrappers ────────────────────────────────────────

/** What the gateway answers to a completed registration. `credential` is the
 *  stored credential id, so a caller can select the row it just created;
 *  `added` distinguishes "another passkey" from first-run enrollment. Both are
 *  optional because the wire shape is the gateway's, not the client's. */
export interface RegistrationOutcome {
  ok: boolean
  credential?: string
  added?: boolean
}

export function verifyRegistration(
  body: unknown,
  enrollToken: string | null,
  add = false,
): Promise<AuthResult<RegistrationOutcome>> {
  return authRequest<RegistrationOutcome>(add ? 'credentials/verify' : 'register/verify', { body, enrollToken })
}

/** `enroll/options`: prove an existing passkey before adding another (design
 *  §8.1). Session-gated; offers only usable credentials. */
export function enrollOptions() {
  return authRequest<RequestOptionsJSON>('enroll/options', {})
}

/** What a completed step-up yields. `url` is present only for a portable grant,
 *  and is `null` when the daemon resolved no origin to build it from. */
export interface EnrollGrant {
  grantToken: string
  expiresAt: string
  url: string | null
}

/** `enroll/verify`: check the step-up assertion.
 *
 *  `grant: "portable"` mints a file-backed grant that can be carried to
 *  another device and returns the link to open there. The default mints the
 *  120 s assertion grant bound to this session, so an in-flight ceremony
 *  cannot be hijacked with the token alone. */
export function enrollVerify(body: unknown) {
  return authRequest<{
    ok: boolean
    grant_token: string
    grant_expires_at: string
    enroll_url?: string | null
  }>('enroll/verify', { body })
}

/** The full step-up: options → assertion → verify → grant.
 *
 *  `grant: "portable"` is the cross-device path: the grant is a file-backed
 *  `ui_token`, not the session-bound assertion grant, so the link it comes
 *  with works in a browser on another machine. `force` replaces a grant that
 *  is already armed. */
export async function stepUpPasskey(
  grant: 'assertion' | 'portable' = 'assertion',
  force = false,
): Promise<AuthResult<EnrollGrant>> {
  const options = await enrollOptions()
  if (!options.ok) return options
  const opts = options.data
  let cred: Credential | null
  try {
    cred = await navigator.credentials.get({ publicKey: toRequestOptions(opts) })
  } catch (e) {
    return { ok: false, code: ceremonyCode(e), error: ceremonyMessage(e) }
  }
  if (!(cred instanceof PublicKeyCredential)) {
    return { ok: false, code: 'ceremony_failed', error: 'no credential was returned' }
  }
  const verified = await enrollVerify({
    ...assertionBody(cred.rawId, cred.response as AuthenticatorAssertionResponse),
    grant,
    force,
  })
  if (!verified.ok) return verified
  return {
    ok: true,
    data: {
      grantToken: verified.data.grant_token,
      expiresAt: verified.data.grant_expires_at,
      url: verified.data.enroll_url ?? null,
    },
  }
}

export function verifyLogin(body: unknown) {
  return authRequest('login/verify', { body })
}

export function logout() {
  return authRequest('logout', {})
}

/** Waive access control: write `mode = "none"` to security.toml from the
 *  browser. Requires the enrollment token (or a CliWindow grant from
 *  `--no-enrollment-token`). The running gateway keeps its current mode
 *  until the next restart. */
export function waiveAccess(enrollToken: string | null): Promise<AuthResult<{ ok: boolean; detail: string }>> {
  return authRequest<{ ok: boolean; detail: string }>('waive', {
    enrollToken,
  })
}

export function listCredentials() {
  return authRequest<CredentialInfo[]>('credentials', { method: 'GET' })
}

export function removeCredential(id: string) {
  return authRequest(`credentials/${encodeURIComponent(id)}`, { method: 'DELETE' })
}

/** What a rename answers with: the stored (normalised) label. */
export interface RenameOutcome {
  ok: boolean
  id: string
  label: string
}

/** Rename a credential — the display label only; it never takes part in
 *  authentication. The gateway trims and bounds it, so the stored label can
 *  differ from what was typed, and the answer is authoritative. */
export function renameCredential(id: string, label: string): Promise<AuthResult<RenameOutcome>> {
  return authRequest<RenameOutcome>(`credentials/${encodeURIComponent(id)}`, {
    method: 'PUT',
    body: { label },
  })
}
