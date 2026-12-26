import { createAction } from '../actions/runner'
import { listPasskeys, makeEnrolLink, removePasskey, renamePasskey, signOut, type Passkey } from '../api/access'
import { getAuthStatus, registerOptions, registerVerify, stepUpOptions, stepUpVerify, type AuthStatus } from '../api/auth'
import type { ApiError, Result } from '../api/client'
import type { PasskeyDevice } from '../auth/gate'
import type { Ports } from '../ports'
import { createStore } from '../store'
import { createItemList } from './list'
import { createSelection } from './selection'

const LABEL_MAX = 64

/** Why a passkey name can't be saved, or null. Seal's own rule: 1 to 64 characters, no control characters. */
export function labelProblem(label: string): string | null {
  const l = label.trim()
  if (!l) return 'Add a name.'
  if (l.length > LABEL_MAX) return `A name has at most ${LABEL_MAX} characters.`
  // eslint-disable-next-line no-control-regex
  if (/[\u0000-\u001f\u007f]/.test(l)) return 'A name cannot contain control characters.'
  return null
}

/** Passkeys that work at this address first, then by name. */
export function sortPasskeys(all: readonly Passkey[]): Passkey[] {
  return [...all].sort((a, b) => Number(b.current) - Number(a.current) || a.label.localeCompare(b.label))
}

/**
 * Whether removing this passkey would leave no passkey that signs in at
 * this address. One registered for another address is always safe to remove.
 */
export function isLastUsable(all: readonly Passkey[], p: Passkey): boolean {
  return p.current && all.filter((k) => k.current).length <= 1
}

const ADDED_VIA: Record<string, string> = {
  cli_token: 'Added from the terminal',
  cli_window: 'Added in an enrolment window',
  assertion: 'Confirmed with an existing passkey',
  ui_token: 'Added from another device',
  legacy: 'Moved over from an older Seal',
}

/** How a passkey was added, in words. */
export function addedViaText(via: string | null): string {
  return via === null ? 'Not recorded' : ADDED_VIA[via] ?? 'Added'
}

/** The first eight characters of a passkey id, as `seal access-control status` prints them. */
export const idPrefix = (id: string): string => id.slice(0, 8)

/** Whether an address only reaches this computer (localhost, 127.0.0.1, ::1). */
export function isLoopback(origin: string | null): boolean {
  if (!origin) return false
  try {
    const host = new URL(origin).hostname
    return host === 'localhost' || host === '127.0.0.1' || host === '[::1]' || host === '::1'
  } catch {
    return false
  }
}

/**
 * The state of making a one-time link. The link is held in memory only:
 * it carries a secret, so it is never written to the tab, and a reload
 * forgets it rather than show a time that may have run out.
 */
export type LinkState =
  | { phase: 'idle' | 'working' | 'cancelled' | 'waiting-elsewhere' }
  | { phase: 'ready'; url: string | null; token: string; expiresAt: number | null }
  | { phase: 'failed' | 'unknown'; message: string }

/** The state of adding a passkey in this browser. */
export type AddHereState =
  | { phase: 'idle' | 'working' | 'cancelled' | 'done' }
  | { phase: 'failed' | 'unknown'; message: string }

type Step<T> = { ok: true; value: T } | { ok: false; cancelled: true } | { ok: false; cancelled: false; error: ApiError }

const fromApi = async <T>(p: Promise<Result<T>>): Promise<Step<T>> => {
  const r = await p
  return r.ok ? r : { ok: false, cancelled: false, error: r.error }
}

const failure = (s: { cancelled: true } | { cancelled: false; error: ApiError }) =>
  s.cancelled ? { phase: 'cancelled' as const }
    : { phase: s.error.kind === 'unknown' ? 'unknown' as const : 'failed' as const, message: s.error.message }

/** The Access page: passkeys, their names, signing out, and adding one by link or in this browser. */
export function createAccessPage(ports: Ports, passkeys: PasskeyDevice) {
  const list = createItemList(() => listPasskeys(ports), (p: Passkey) => p.id)
  const selection = createSelection(ports.tabStore, 'access')
  const status = createStore<AuthStatus | null>(null)
  const link = createStore<LinkState>({ phase: 'idle' })
  const addHere = createStore<AddHereState>({ phase: 'idle' })
  void getAuthStatus(ports).then((r) => { if (r.ok) status.set(r.value) })

  /** Confirm with a passkey this browser already has. */
  const confirm = async (): Promise<Step<Record<string, string>>> => {
    const opts = await fromApi(stepUpOptions(ports))
    if (!opts.ok) return opts
    const proof = await passkeys.get(opts.value)
    if (!proof.ok) return proof.code === 'not_allowed' ? { ok: false, cancelled: true } : { ok: false, cancelled: false, error: { kind: 'failed', message: proof.message } }
    return { ok: true, value: proof.body }
  }

  return {
    list,
    selection,
    status,
    link,
    addHere,
    rename: createAction(async ({ id, label }: { id: string; label: string }) => {
      const problem = labelProblem(label)
      if (problem) return { ok: false, error: { kind: 'refused', message: problem } } as const
      const r = await renamePasskey(ports, id, label.trim())
      const cur = (list.get().data ?? []).find((p) => p.id === id)
      if (r.ok && cur) list.put({ ...cur, label: r.value.label })
      else if (!r.ok && r.error.kind === 'unknown') await list.reload()
      return r
    }),
    /**
     * Remove one passkey. Seal refuses the last one that signs in here;
     * that refusal says to add another first. On success the list and the
     * selection drop it.
     */
    remove: createAction(async (id: string) => {
      const r = await removePasskey(ports, id)
      if (r.ok) {
        list.remove(id)
        selection.choose({ kind: 'none' })
        return r
      }
      if (r.error.code === 'last_credential') {
        return { ok: false, error: { ...r.error, message: 'This is the last passkey that signs in here. Add another passkey first.' } } as const
      }
      if (r.error.kind === 'unknown') await list.reload()
      return r
    }),
    signOut: createAction(() => signOut(ports)),
    /** Make a one-time link. `replace` is for when a link made earlier is still waiting. */
    async makeLink(replace = false): Promise<void> {
      if (link.get().phase === 'working') return
      link.set({ phase: 'working' })
      const proof = await confirm()
      if (!proof.ok) { link.set(failure(proof)); return }
      const r = await makeEnrolLink(ports, proof.value, replace)
      if (r.ok) {
        const at = r.value.expiresAt === null ? NaN : Date.parse(r.value.expiresAt)
        link.set({ phase: 'ready', url: r.value.url, token: r.value.token, expiresAt: Number.isFinite(at) ? at : null })
      } else if (r.error.code === 'grant_outstanding') link.set({ phase: 'waiting-elsewhere' })
      else link.set(failure({ cancelled: false, error: r.error }))
    },
    forgetLink: () => link.set({ phase: 'idle' }),
    /** Register another passkey in this browser, after confirming with one it already has. */
    async addInThisBrowser(): Promise<void> {
      if (addHere.get().phase === 'working') return
      addHere.set({ phase: 'working' })
      const proof = await confirm()
      if (!proof.ok) { addHere.set(failure(proof)); return }
      const grant = await fromApi(stepUpVerify(ports, proof.value))
      if (!grant.ok) { addHere.set(failure(grant)); return }
      const token = grant.value.grant_token
      const opts = await fromApi(registerOptions(ports, token, 'add'))
      if (!opts.ok) { addHere.set(failure(opts)); return }
      const made = await passkeys.create(opts.value)
      if (!made.ok) {
        addHere.set(made.code === 'not_allowed' ? { phase: 'cancelled' } : { phase: 'failed', message: made.message })
        return
      }
      const verified = await fromApi(registerVerify(ports, made.body, token, 'add'))
      if (!verified.ok) { addHere.set(failure(verified)); return }
      addHere.set({ phase: 'done' })
      await list.reload()
    },
  }
}

export type AccessPage = ReturnType<typeof createAccessPage>
