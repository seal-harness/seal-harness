import type { ApiError } from '../api/client'
import {
  getAuthStatus, loginOptions, loginVerify, registerOptions, registerVerify,
  stepUpOptions, stepUpVerify, waiveAccess, type AuthStatus, type RegisterTarget,
} from '../api/auth'
import { signOut } from '../api/access'
import type { Result } from '../api/client'
import { backoffDelay } from '../connection/backoff'
import type { Ports } from '../ports'
import { createStore, type Store } from '../store'
import { onSignedOut } from './signedOut'
import type { CreationOptionsJSON, RequestOptionsJSON } from './passkey'

/** Whether this page can show a passkey prompt at all. */
export type PasskeySupport = 'ok' | 'insecure' | 'unsupported'

export type DeviceResult = { ok: true; body: Record<string, string> } | { ok: false; code: string; message: string }

/** The browser's passkey prompt, passed in so the core never touches it. */
export interface PasskeyDevice {
  support(): PasskeySupport
  create(options: CreationOptionsJSON): Promise<DeviceResult>
  get(options: RequestOptionsJSON): Promise<DeviceResult>
}

/**
 * Why the last sign-in or registration didn't work:
 * - `cancelled`: the browser prompt ended without a passkey; nothing was sent.
 * - `link-refused`: the server no longer accepts the link's token.
 * - `no-link`: adding a passkey needs a link from the terminal.
 * - `sign-in-first`: this gateway wants an existing passkey first.
 * - `unknown`: no answer in time; it may or may not have happened.
 */
export type GateFailure =
  | { kind: 'cancelled' | 'link-refused' | 'no-link' | 'sign-in-first' }
  | { kind: 'other' | 'unknown'; message: string; code?: string }

export type GateState = {
  /** The last answer to the status check; `checking` only before the first. */
  load: 'checking' | 'ready' | 'unreachable'
  /** A status check is running now. */
  checking: boolean
  status: AuthStatus | null
  /** When the status was last asked for and got no answer. */
  lastTried: number | null
  /** The enrolment link's token, when this tab has one. */
  token: string | null
  busy: null | 'sign-in' | 'register' | 'waive'
  failure: GateFailure | null
  /** The person asked to add this device instead of signing in. */
  addingDevice: boolean
}

export type GateScreen =
  | { kind: 'checking' }
  | { kind: 'unreachable' }
  | { kind: 'sign-in' }
  | { kind: 'pass'; protected: boolean }
  | { kind: 'enrol'; mode: 'first' | 'add' }

function screenFor(status: AuthStatus, token: string | null, addingDevice: boolean): GateScreen {
  const hasPasskeys = status.usable_credentials > 0
  if (status.state === 'passkey' && token !== null && (status.authenticated || hasPasskeys)) return { kind: 'enrol', mode: 'add' }
  if (status.state === 'passkey' && status.authenticated) return { kind: 'pass', protected: true }
  if (status.state === 'open') return { kind: 'pass', protected: false }
  if (status.state === 'passkey' && hasPasskeys) return addingDevice ? { kind: 'enrol', mode: 'add' } : { kind: 'sign-in' }
  // Not set up yet, or passkeys that can't be used at this address.
  return { kind: 'enrol', mode: 'first' }
}

/** What the gate shows. Once the app is open, a failed re-check keeps it open. */
export function gateScreen(s: GateState): GateScreen {
  if (s.status === null) return s.load === 'unreachable' ? { kind: 'unreachable' } : { kind: 'checking' }
  const screen = screenFor(s.status, s.token, s.addingDevice)
  if (s.load === 'unreachable' && screen.kind !== 'pass') return { kind: 'unreachable' }
  return screen
}

/** A link token is needed to add a passkey or turn protection off, unless the terminal opened a window for it. */
export function needsLink(s: GateState): boolean {
  return s.token === null && s.status?.enrollment_via !== 'cli_window'
}

/** The address passkeys are checked at, when this page was opened at another one; null when they agree or none is set. */
export function wrongAddress(status: AuthStatus, here: string): string | null {
  return status.origin && status.origin !== here ? status.origin : null
}

/** The gateway has passkeys, but none can sign in here: they were registered for another address. */
export function passkeysElsewhere(status: AuthStatus): boolean {
  return status.state === 'passkey' && status.usable_credentials === 0 && status.rp_mismatch === true
}

const TOKEN_KEY = 'seal.enroll-token'
// How often to ask a gateway that isn't answering whether this browser may
// come in. A page left open on a stopped server asks once a minute rather
// than twice a minute at the first retries, and still notices a gateway that
// comes back within a couple of seconds.
export const GATE_RETRY = { baseMs: 2000, capMs: 60_000 }

type Step<T> = { ok: true; value: T } | { ok: false; failure: GateFailure }

function fromApi(error: ApiError): GateFailure {
  switch (error.code) {
    case 'grant_invalid': return { kind: 'link-refused' }
    case 'grant_required': return { kind: 'no-link' }
    case 'step_up_required': return { kind: 'sign-in-first' }
  }
  return error.kind === 'unknown'
    ? { kind: 'unknown', message: error.message }
    : { kind: 'other', message: error.message, ...(error.code ? { code: error.code } : {}) }
}

function fromDevice(r: { code: string; message: string }): GateFailure {
  return r.code === 'not_allowed' ? { kind: 'cancelled' } : { kind: 'other', message: r.message, code: r.code }
}

const api = async <T>(p: Promise<{ ok: true; value: T } | { ok: false; error: ApiError }>): Promise<Step<T>> => {
  const r = await p
  return r.ok ? r : { ok: false, failure: fromApi(r.error) }
}

const device = async (p: Promise<DeviceResult>): Promise<Step<Record<string, string>>> => {
  const r = await p
  return r.ok ? { ok: true, value: r.body } : { ok: false, failure: fromDevice(r) }
}

export type Gate = Store<GateState> & {
  refresh(): Promise<void>
  /** A token from an enrolment link opened in this tab. */
  useLink(token: string): void
  /** Put the link aside without using it. Nothing is revoked on the server. */
  dropLink(): void
  addDevice(adding: boolean): void
  signIn(): Promise<void>
  register(): Promise<void>
  waive(): Promise<void>
  /** End this browser's sign-in; the status is read again afterwards. */
  signOut(): Promise<Result<unknown>>
  /** Checks sign-in again once whenever a request or the stream hints at a lost sign-in. */
  follow(): () => void
  dispose(): void
}

export function createGate(ports: Ports, passkeys: PasskeyDevice): Gate {
  const store = createStore<GateState>({
    load: 'checking', checking: false, status: null, lastTried: null,
    token: ports.tabStore.get(TOKEN_KEY), busy: null, failure: null, addingDevice: false,
  })
  const patch = (p: Partial<GateState>) => store.update((s) => ({ ...s, ...p }))
  let attempt = 0
  let cancelRetry: (() => void) | null = null

  const forgetToken = () => {
    ports.tabStore.remove(TOKEN_KEY)
    patch({ token: null })
  }

  const refresh = async () => {
    cancelRetry?.()
    cancelRetry = null
    patch({ checking: true })
    const r = await getAuthStatus(ports)
    if (r.ok) {
      attempt = 0
      patch({ load: 'ready', checking: false, status: r.value })
      return
    }
    patch({ load: 'unreachable', checking: false, lastTried: ports.clock.now() })
    cancelRetry = ports.clock.setTimer(backoffDelay(attempt++, GATE_RETRY), () => void refresh())
  }

  /** Run one action at a time; on success re-read the status. */
  const run = async (busy: NonNullable<GateState['busy']>, steps: () => Promise<Step<unknown>>) => {
    if (store.get().busy !== null) return
    patch({ busy, failure: null })
    const r = await steps()
    if (!r.ok) {
      if (r.failure.kind === 'link-refused') forgetToken()
      patch({ busy: null, failure: r.failure })
      return
    }
    await refresh()
    patch({ busy: null, addingDevice: false })
  }

  const register = () => run('register', async () => {
    const s = store.get()
    const target: RegisterTarget = (s.status?.usable_credentials ?? 0) > 0 ? 'add' : 'bootstrap'
    let token = s.token
    let opts = await api(registerOptions(ports, token, target))
    if (!opts.ok && opts.failure.kind === 'sign-in-first' && s.status?.authenticated) {
      // Signed in: prove an existing passkey once, then try again with the grant it gives.
      const stepOpts = await api(stepUpOptions(ports))
      if (!stepOpts.ok) return stepOpts
      const proof = await device(passkeys.get(stepOpts.value))
      if (!proof.ok) return proof
      const grant = await api(stepUpVerify(ports, proof.value))
      if (!grant.ok) return grant
      token = grant.value.grant_token
      opts = await api(registerOptions(ports, token, target))
    }
    if (!opts.ok) return opts
    const created = await device(passkeys.create(opts.value))
    if (!created.ok) return created
    const verified = await api(registerVerify(ports, created.value, token, target))
    // Spent: this device now has the passkey the link existed to add.
    if (verified.ok) forgetToken()
    return verified
  })

  return {
    get: store.get,
    subscribe: store.subscribe,
    refresh,
    useLink(token) {
      try { ports.tabStore.set(TOKEN_KEY, token) } catch { /* kept for this page only */ }
      patch({ token, failure: null })
    },
    dropLink() {
      forgetToken()
      patch({ failure: null, addingDevice: false })
    },
    addDevice: (adding) => patch({ addingDevice: adding, failure: null }),
    signIn: () => run('sign-in', async () => {
      const opts = await api(loginOptions(ports))
      if (!opts.ok) return opts
      const assertion = await device(passkeys.get(opts.value))
      if (!assertion.ok) return assertion
      return api(loginVerify(ports, assertion.value))
    }),
    register,
    waive: () => run('waive', async () => {
      const r = await api(waiveAccess(ports, store.get().token))
      if (r.ok) forgetToken()
      return r
    }),
    async signOut() {
      const r = await signOut(ports)
      if (r.ok) await refresh()
      return r
    },
    follow: () => onSignedOut(() => {
      const s = store.get()
      if (s.busy === null && !s.checking) void refresh()
    }),
    dispose() {
      cancelRetry?.()
      cancelRetry = null
    },
  }
}
