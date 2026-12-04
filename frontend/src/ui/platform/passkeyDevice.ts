import type { DeviceResult, PasskeyDevice } from '../../core/auth/gate'
import {
  assertionBody, attestationBody, ceremonyCode, ceremonyMessage, toCreationOptions, toRequestOptions,
} from '../../core/auth/passkey'

const noCredential: DeviceResult = { ok: false, code: 'ceremony_failed', message: 'no credential was returned' }

/** The browser's passkey prompt. */
export const browserPasskeys: PasskeyDevice = {
  support() {
    if (window.isSecureContext !== true) return 'insecure'
    return typeof window.PublicKeyCredential === 'undefined' ? 'unsupported' : 'ok'
  },
  async create(options) {
    try {
      const cred = await navigator.credentials.create({ publicKey: toCreationOptions(options) })
      if (!(cred instanceof PublicKeyCredential)) return noCredential
      return { ok: true, body: attestationBody(cred.rawId, cred.response as AuthenticatorAttestationResponse) }
    } catch (e) {
      return { ok: false, code: ceremonyCode(e), message: ceremonyMessage(e) }
    }
  },
  async get(options) {
    try {
      const cred = await navigator.credentials.get({ publicKey: toRequestOptions(options) })
      if (!(cred instanceof PublicKeyCredential)) return noCredential
      return { ok: true, body: assertionBody(cred.rawId, cred.response as AuthenticatorAssertionResponse) }
    } catch (e) {
      return { ok: false, code: ceremonyCode(e), message: ceremonyMessage(e) }
    }
  },
}
