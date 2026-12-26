import { arr, DecodeError, nullable, num, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

/** How Seal signs in to a repository: its own deploy key, an access token, or a bot account's token. */
export type RepoSignIn = 'deploy_key' | 'pat' | 'machine_user'

/** One repository as the settings page sees it. Only the vault key's name is known here, never a token. */
export type Repo = {
  id: string
  url: string
  vcsKind: string
  signIn: RepoSignIn
  vaultKey: string
  username: string | null
  /** The deploy key's public half, when Seal made one. */
  publicKey: string | null
}

const signIn: Decoder<RepoSignIn> = (v, at = '') => {
  if (v === 'deploy_key' || v === 'pat' || v === 'machine_user') return v
  throw new DecodeError(`${at}: unknown sign-in kind`)
}

const wire = obj({
  id: str,
  url: str,
  vcs_kind: str,
  credential: obj({ kind: signIn, vault_key: str, username: nullable(str) }),
  deploy_key_public: nullable(str),
})

const repo: Decoder<Repo> = (v, at) => {
  const w = wire(v, at)
  return {
    id: w.id, url: w.url, vcsKind: w.vcs_kind, signIn: w.credential.kind, vaultKey: w.credential.vault_key,
    username: w.credential.username, publicKey: w.deploy_key_public,
  }
}

/** The body Seal takes for a repository. `token` is write-only and goes straight to the vault. */
export type RepoBody = {
  id?: string
  url: string
  vcs_kind: string
  credential: { kind: RepoSignIn; vault_key: string; username?: string }
  token?: string
  generate_key?: boolean
}

const path = (id: string) => `/api/repos/${encodeURIComponent(id)}`

export const listRepos = (ports: Ports): Promise<Result<Repo[]>> =>
  request(ports, { method: 'GET', path: '/api/repos' }, arr(repo))

/** Create a repository. Seal replaces one with the same id, so callers check first. */
export const createRepo = (ports: Ports, body: RepoBody): Promise<Result<Repo>> =>
  request(ports, { method: 'POST', path: '/api/repos', body }, repo, 60_000)

export const updateRepo = (ports: Ports, id: string, body: RepoBody): Promise<Result<Repo>> =>
  request(ports, { method: 'PUT', path: path(id), body }, repo)

export const deleteRepo = (ports: Ports, id: string): Promise<Result<null>> =>
  request(ports, { method: 'DELETE', path: path(id) }, () => null)

/**
 * Whether Seal can read a repository with its saved sign-in. A failure
 * carries only a cause code; the client words it, never the host.
 */
export type RepoCheck =
  | { ok: true; how: 'https' | 'ssh'; latencyMs: number }
  | { ok: false; cause: string }

const repoCheck: Decoder<RepoCheck> = (v, at = '') => {
  const o = (typeof v === 'object' && v !== null ? v : {}) as Record<string, unknown>
  if (o.ok === true) {
    const how = o.how === 'ssh' ? 'ssh' : o.how === 'https' ? 'https' : null
    if (how === null) throw new DecodeError(`${at}.how: unknown way`)
    return { ok: true, how, latencyMs: num(o.latencyMs, `${at}.latencyMs`) }
  }
  if (o.ok === false) return { ok: false, cause: str(o.cause, `${at}.cause`) }
  throw new DecodeError(`${at}.ok: true or false`)
}

/** GitHub gets 10 seconds; the deadline leaves room for the vault and the way there. */
const CHECK_DEADLINE_MS = 20_000

/** Check the saved sign-in against the repository. Nothing is stored. */
export const checkRepo = (ports: Ports, id: string): Promise<Result<RepoCheck>> =>
  request(ports, { method: 'POST', path: `${path(id)}/check`, body: {} }, repoCheck, CHECK_DEADLINE_MS)

/**
 * A repository's branches and its default one, as GitHub lists them to the
 * saved sign-in. A failure carries only the access check's cause code.
 */
export type RepoBranches =
  | { ok: true; branches: string[]; defaultBranch: string | null; truncated: boolean }
  | { ok: false; cause: string }

const repoBranches: Decoder<RepoBranches> = (v, at = '') => {
  const o = (typeof v === 'object' && v !== null ? v : {}) as Record<string, unknown>
  if (o.ok === true) {
    return {
      ok: true,
      branches: arr(str)(o.branches, `${at}.branches`),
      defaultBranch: nullable(str)(o.default, `${at}.default`),
      truncated: o.truncated === true,
    }
  }
  if (o.ok === false) return { ok: false, cause: str(o.cause, `${at}.cause`) }
  throw new DecodeError(`${at}.ok: true or false`)
}

/** List the branches of a repository from Settings. Nothing is stored. */
export const listBranches = (ports: Ports, id: string): Promise<Result<RepoBranches>> =>
  request(ports, { method: 'GET', path: `${path(id)}/branches` }, repoBranches, CHECK_DEADLINE_MS)
