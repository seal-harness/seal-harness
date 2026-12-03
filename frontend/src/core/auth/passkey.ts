/**
 * Passkey helpers with no browser access: token normalising, base64url,
 * the browser prompt's error names mapped to codes and sentences, and the
 * conversion between the gateway's option JSON and the browser's options.
 *
 * The option JSON goes to `navigator.credentials` verbatim, which is why its
 * fields stay camelCase, unlike the rest of the API.
 */

/** A pasted full URL contributes only its `#enroll=` fragment; a bare token is
 *  taken as-is. The server's tokens are lowercase hex, so input is lowercased
 *  and trimmed rather than validated as hex here (a wrong token must reach the
 *  server to be told so). */
export function normaliseToken(raw: string): string {
  const fromUrl = raw.includes('#') ? (raw.split('#').pop() ?? '') : raw
  return fromUrl.trim().replace(/^#?(enroll)?=/, '').trim().toLowerCase()
}

/** The token in an address fragment of the form `#enroll=<token>`, or null. */
export function tokenFromHash(hash: string): string | null {
  const m = hash.match(/^#enroll=(.+)$/)
  if (!m) return null
  let raw = m[1] ?? ''
  try { raw = decodeURIComponent(raw) } catch { /* keep it as typed */ }
  return normaliseToken(raw) || null
}

export function bytesToB64url(buffer: ArrayBuffer): string {
  const bytes = new Uint8Array(buffer)
  let binary = ''
  for (const b of bytes) binary += String.fromCharCode(b)
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

/** Decode base64url into an ArrayBuffer (a valid `BufferSource` for WebAuthn). */
export function b64urlToBytes(value: string): ArrayBuffer {
  const padded = value.replace(/-/g, '+').replace(/_/g, '/')
  const binary = atob(padded + '='.repeat((4 - (padded.length % 4)) % 4))
  const buffer = new ArrayBuffer(binary.length)
  const view = new Uint8Array(buffer)
  for (let i = 0; i < binary.length; i += 1) view[i] = binary.charCodeAt(i)
  return buffer
}

/** Map an error from `navigator.credentials` onto our code vocabulary. */
export function ceremonyCode(err: unknown): string {
  // A DOMException is not an Error subclass in every engine, so read `.name`
  // structurally rather than via `instanceof`.
  const name = (err as { name?: string } | null)?.name ?? ''
  switch (name) {
    case 'NotAllowedError':
      // Cancelled, timed out, or no such credential on this device.
      return 'not_allowed'
    case 'InvalidStateError':
      return 'already_registered'
    case 'SecurityError':
      return 'origin_mismatch'
    case 'NotSupportedError':
      return 'unsupported'
    default:
      return 'ceremony_failed'
  }
}

/** A sentence for an error from `navigator.credentials`. */
export function ceremonyMessage(err: unknown): string {
  const name = (err as { name?: string } | null)?.name ?? ''
  switch (name) {
    case 'NotAllowedError':
      return 'The passkey prompt was cancelled or timed out.'
    case 'SecurityError':
      // The browser's own sentence is the only thing that separates "this is an
      // IP, which can never be an RP ID" from "the origin and rp_id disagree".
      return `This address cannot use passkeys: ${
        err instanceof Error && err.message ? err.message : 'the browser refused the ceremony'
      }. The gateway's origin and rp_id must be an https hostname that matches this page — an IP address can never be a relying-party id.`
    case 'InvalidStateError':
      return 'That passkey is already registered on this device.'
    case 'NotSupportedError':
      return 'This browser or device cannot use passkeys.'
    default:
      return err instanceof Error ? err.message : 'the passkey ceremony failed'
  }
}

// ── JSON shapes sent to navigator.credentials (camelCase, verbatim) ──────

export interface CreationOptionsJSON {
  challenge: string
  rp: { id: string; name: string }
  user: { id: string; name: string; displayName: string }
  pubKeyCredParams: PublicKeyCredentialParameters[]
  timeout: number
  attestation: AttestationConveyancePreference
  authenticatorSelection: AuthenticatorSelectionCriteria
  excludeCredentials?: { type: PublicKeyCredentialType; id: string }[]
}

export interface RequestOptionsJSON {
  challenge: string
  rpId: string
  timeout: number
  userVerification: UserVerificationRequirement
  allowCredentials?: { type: PublicKeyCredentialType; id: string }[]
}

export function toCreationOptions(opts: CreationOptionsJSON): PublicKeyCredentialCreationOptions {
  return {
    challenge: b64urlToBytes(opts.challenge),
    rp: { id: opts.rp.id, name: opts.rp.name },
    user: { id: b64urlToBytes(opts.user.id), name: opts.user.name, displayName: opts.user.displayName },
    pubKeyCredParams: opts.pubKeyCredParams,
    timeout: opts.timeout,
    attestation: opts.attestation,
    authenticatorSelection: opts.authenticatorSelection,
    excludeCredentials: (opts.excludeCredentials ?? []).map((c) => ({ type: c.type, id: b64urlToBytes(c.id) })),
  }
}

export function toRequestOptions(opts: RequestOptionsJSON): PublicKeyCredentialRequestOptions {
  return {
    challenge: b64urlToBytes(opts.challenge),
    rpId: opts.rpId,
    timeout: opts.timeout,
    userVerification: opts.userVerification,
    allowCredentials: (opts.allowCredentials ?? []).map((c) => ({ type: c.type, id: b64urlToBytes(c.id) })),
  }
}

/** The body for `register/verify` from a new credential's response. */
export function attestationBody(rawId: ArrayBuffer, r: AuthenticatorAttestationResponse): Record<string, string> {
  return {
    clientDataJSON: bytesToB64url(r.clientDataJSON),
    attestationObject: bytesToB64url(r.attestationObject),
    rawId: bytesToB64url(rawId),
  }
}

/** The body for `login/verify` (and the step-up) from an assertion. */
export function assertionBody(rawId: ArrayBuffer, r: AuthenticatorAssertionResponse): Record<string, string> {
  return {
    clientDataJSON: bytesToB64url(r.clientDataJSON),
    authenticatorData: bytesToB64url(r.authenticatorData),
    signature: bytesToB64url(r.signature),
    rawId: bytesToB64url(rawId),
  }
}
