import type { ApiError, Result } from '../api/client'
import { getFeatures } from '../api/health'
import { checkRepo, createRepo, deleteRepo, listRepos, updateRepo, type Repo, type RepoBody, type RepoCheck, type RepoSignIn } from '../api/repos'
import { listSecretNames } from '../api/secrets'
import type { Ports } from '../ports'
import { createStore } from '../store'
import type { Drift } from './drafts'
import type { Tone } from './providers'
import { createItemList } from './list'
import { createSelection } from './selection'
import { secretNameProblem } from './secrets'

export const SIGN_IN: Record<RepoSignIn, { label: string; about: string }> = {
  pat: { label: 'Personal Access Token', about: 'A token from your GitHub account' },
  deploy_key: { label: 'Deploy key', about: 'A key that works for this repository only' },
  machine_user: { label: 'Bot account', about: 'A separate GitHub account that Seal works as' },
}

/** The hosts Seal accepts repositories from. */
export const HOSTS = ['github.com'] as const

/** A repository address in its parts. `ssh` says which form it is written in. */
export type Address = { host: string; owner: string; name: string; ssh: boolean }

const SSH = /^git@([^:/\s]+):([^/\s]+)\/([^/\s]+?)(?:\.git)?\/?$/
const WEB = /^(?:https?:\/\/)?([^/\s:]+\.[^/\s:]+)\/([^/\s]+)\/([^/\s]+?)(?:\.git)?\/?$/

/** Split an address written as `git@host:owner/name.git`, `https://host/owner/name`, or `host/owner/name`. */
export function splitAddress(text: string): Address | null {
  const t = text.trim()
  const ssh = SSH.exec(t)
  if (ssh) return { host: ssh[1] ?? '', owner: ssh[2] ?? '', name: ssh[3] ?? '', ssh: true }
  const web = WEB.exec(t)
  return web ? { host: web[1] ?? '', owner: web[2] ?? '', name: web[3] ?? '', ssh: false } : null
}

/** The address Seal stores: a deploy key signs in over SSH, a token over HTTPS. */
export function addressFor(a: Omit<Address, 'ssh'>, ssh: boolean): string {
  return ssh ? `git@${a.host}:${a.owner}/${a.name}.git` : `https://${a.host}/${a.owner}/${a.name}.git`
}

/** The repository's id in Seal: its name, with anything Seal can't use in an id made a dash. */
export const repoIdFor = (name: string): string => name.trim().replace(/[^A-Za-z0-9_-]/g, '-')

/** Where Seal keeps the secret for a new repository, named after its id and sign-in kind. */
export const vaultKeyFor = (id: string, kind: RepoSignIn): string => `seal-${kind}-${id}`

const OWNER = /^[A-Za-z0-9][A-Za-z0-9-]*$/
const NAME = /^[A-Za-z0-9._-]+$/

/**
 * The Add form. `id` is the name in Seal: null until the person types one,
 * so it follows the repository name. `secret` names a stored secret to use
 * as the token instead of pasting one; empty when a token is pasted.
 */
export type NewRepoForm = { host: string; owner: string; name: string; signIn: RepoSignIn; username: string; token: string; id: string | null; secret: string }

/**
 * A new repository signs in with a token. Deliberate, against the guidance in
 * the git opcodes design (which calls a deploy key the preferred kind because
 * a token has to reach `git` on the execution machine): the token is the row
 * offered first, so it is the one the form starts on. Switching to Deploy key
 * is one click, and Seal still makes that key and shows its public half.
 */
export const emptyNewRepo = (): NewRepoForm => ({ host: HOSTS[0], owner: '', name: '', signIn: 'pat', username: '', token: '', id: null, secret: '' })

const usesToken = (k: RepoSignIn) => k !== 'deploy_key'

const ID = /^[A-Za-z0-9_-]+$/

function partsProblem(owner: string, name: string): string | null {
  if (!owner.trim() || !name.trim()) return 'Add an owner and a repository name.'
  if (!OWNER.test(owner.trim())) return 'An owner uses letters, digits and dashes.'
  if (!NAME.test(name.trim()) || name.trim().startsWith('.')) return 'A repository name uses letters, digits, dots, dashes and underscores.'
  return null
}

/** Whether the name Seal would take from the repository name alone is already used. */
export const idTaken = (f: NewRepoForm, repos: readonly Repo[]): boolean => repos.some((r) => r.id === repoIdFor(f.name))

/**
 * The new repository's name in Seal: the one typed, else the repository
 * name, else, when another repository already has that, owner and name.
 */
export function newRepoId(f: NewRepoForm, repos: readonly Repo[]): string {
  if (f.id !== null) return f.id.trim()
  return idTaken(f, repos) ? repoIdFor(`${f.owner.trim()}-${f.name.trim()}`) : repoIdFor(f.name)
}

/** Why the Add form can't be sent yet, or null. An id already in use is refused: Seal would replace that repository. */
export function newRepoProblem(f: NewRepoForm, repos: readonly Repo[]): string | null {
  const parts = partsProblem(f.owner, f.name)
  if (parts) return parts
  const id = newRepoId(f, repos)
  if (!ID.test(id)) return 'A name in Seal uses letters, digits, dashes and underscores.'
  if (repos.some((r) => r.id === id)) return `A repository called ${id} is already set up. Creating it again would replace it.`
  if (f.signIn === 'machine_user' && !f.username.trim()) return "Add the bot account's user name."
  if (usesToken(f.signIn) && !f.secret && !f.token.trim()) return 'Add the access token, or choose a stored secret.'
  return null
}

/** The body for a new repository. A chosen stored secret is used as it is, and no token is sent. */
export function newRepoBody(f: NewRepoForm, repos: readonly Repo[]): RepoBody {
  const id = newRepoId(f, repos)
  const token = f.token.trim()
  const stored = usesToken(f.signIn) && f.secret !== ''
  return {
    id,
    url: addressFor({ host: f.host, owner: f.owner.trim(), name: f.name.trim() }, !usesToken(f.signIn)),
    vcs_kind: 'github',
    credential: { kind: f.signIn, vault_key: stored ? f.secret : vaultKeyFor(id, f.signIn), ...(f.signIn === 'machine_user' ? { username: f.username.trim() } : {}) },
    ...(!usesToken(f.signIn) ? { generate_key: true } : stored ? {} : { token }),
  }
}

/**
 * The vault key names Seal itself reads. A token stored under one of these
 * would be used as that credential — a provider API key, an OAuth token, or a
 * channel bot token — so the wizard refuses them (design §5.1).
 *
 * The list is a snapshot, not a boundary: the vault is one flat namespace with
 * no ownership, so it will fall behind the next credential Seal adds. The
 * durable fix (a reserved prefix, or an existence check where the step writes)
 * changes `/api/secrets` repo-wide and is a separate change.
 */
export const SEAL_VAULT_KEYS: readonly string[] = [
  // Provider credentials (Seal.Providers.Registry.vaultKeyName).
  'ANTHROPIC_API_KEY', 'OLLAMA_API_KEY', 'OLLAMA_CLOUD_API_KEY',
  'OPENROUTER_API_KEY', 'OPENAI_API_KEY', 'OPENAI_COMPATIBLE_API_KEY',
  // The Anthropic OAuth token bucket (Registry.hs:217).
  'ANTHROPIC_OAUTH_TOKENS',
  // Channel credentials (Seal.Channels.Config.telegramVaultKeyFor).
  'TELEGRAM_BOT_TOKEN',
]

/** Seal's own names that are a prefix rather than a fixed name: a custom
 *  OpenAI-compatible instance and a second Telegram channel are suffixed. */
const SEAL_VAULT_KEY_PREFIXES: readonly string[] = ['PROVIDER_APIKEY_', 'TELEGRAM_BOT_TOKEN_']

/**
 * Why a token cannot be kept under this name, or null. It is
 * `secretNameProblem`'s charset rule plus a refusal of the names Seal itself
 * reads — the one collision that is silent and harmful.
 */
export function tokenNameProblem(name: string): string | null {
  const base = secretNameProblem(name)
  if (base) return base
  // Uppercased for comparison only: the charset rule permits either case, and
  // `telegram_bot_token` is the same vault slot as `TELEGRAM_BOT_TOKEN`.
  const n = name.trim().toUpperCase()
  if (SEAL_VAULT_KEYS.includes(n) || SEAL_VAULT_KEY_PREFIXES.some((p) => n.startsWith(p))) {
    return 'That name is one of Seal’s own keys.'
  }
  return null
}

/** Why the wizard's Add form cannot be sent yet, or null. */
export function wizardRepoProblem(f: NewRepoForm): string | null {
  return partsProblem(f.owner, f.name)
    ?? tokenNameProblem(f.secret)
    ?? (f.token.trim() ? null : 'Add the access token.')
}

/**
 * The body for the wizard's Add form. Unlike `newRepoBody`, a typed name here
 * means "store the token under this name" — not "reuse a stored secret" — so
 * the token is always sent. `kind` is always `'pat'`: this page registers
 * access-token repositories only.
 */
export function wizardRepoBody(f: NewRepoForm): RepoBody {
  return {
    id: f.id !== null && f.id.trim() !== '' ? f.id.trim() : repoIdFor(f.name),
    url: addressFor({ host: f.host, owner: f.owner.trim(), name: f.name.trim() }, false),
    vcs_kind: 'github',
    credential: { kind: 'pat', vault_key: f.secret.trim() },
    token: f.token.trim(),
  }
}

/** What the editor of one repository changes: the address parts, and a new token for token sign-in. */
export type RepoForm = { owner: string; name: string; token: string }

export function formOfRepo(r: Repo): RepoForm {
  const a = splitAddress(r.url)
  return { owner: a?.owner ?? '', name: a?.name ?? '', token: '' }
}

/** The new address, or the stored one when the parts are unchanged or it can't be split. */
function urlFor(r: Repo, f: RepoForm): string {
  const a = splitAddress(r.url)
  if (!a || (a.owner === f.owner.trim() && a.name === f.name.trim())) return r.url
  return addressFor({ host: a.host, owner: f.owner.trim(), name: f.name.trim() }, a.ssh)
}

export const repoChanged = (r: Repo, f: RepoForm): boolean => urlFor(r, f) !== r.url || f.token.trim() !== ''

export function repoChangeProblem(r: Repo, f: RepoForm): string | null {
  if (f.token && !f.token.trim()) return 'The token is only spaces.'
  return splitAddress(r.url) ? partsProblem(f.owner, f.name) : null
}

/**
 * The body for a save. The sign-in stays exactly as stored, so Seal keeps
 * the deploy key or the token; a typed token replaces the stored one.
 */
export function repoChangeBody(r: Repo, f: RepoForm): RepoBody {
  const token = f.token.trim()
  return {
    url: urlFor(r, f),
    vcs_kind: r.vcsKind,
    credential: { kind: r.signIn, vault_key: r.vaultKey, ...(r.username !== null ? { username: r.username } : {}) },
    ...(token && usesToken(r.signIn) ? { token } : {}),
  }
}

/** The parts of a repository a save sends back: the rest (its deploy key) a save never replaces. */
const sameStored = (a: Repo, b: Repo) =>
  a.url === b.url && a.vcsKind === b.vcsKind && a.signIn === b.signIn && a.vaultKey === b.vaultKey && a.username === b.username

/**
 * The open repository after the list loaded again: an unedited form follows
 * the newer version; an edited one is kept, still counted from where it started.
 */
export function repoOnReload(base: Repo, form: RepoForm, now: Repo): { base: Repo; form: RepoForm } {
  return repoChanged(base, form) ? { base, form } : { base: now, form: formOfRepo(now) }
}

/**
 * Whether the repository changed elsewhere since its form was edited from
 * `base`. A stored token is never shown, so a token changed elsewhere can't
 * be seen; only the address and sign-in can.
 */
export function repoDrift(base: Repo, form: RepoForm, now: Repo): Drift {
  if (!repoChanged(base, form) || sameStored(base, now)) return 'none'
  const a = splitAddress(now.url)
  const agrees = now.signIn === base.signIn && a !== null && a.owner === form.owner.trim() && a.name === form.name.trim() && form.token.trim() === ''
  return agrees ? 'none' : 'changed'
}

/** A deploy-key settings page on GitHub for a repository, or null for another host. */
export function deployKeysPage(r: Repo): string | null {
  const a = splitAddress(r.url)
  return a && a.host === 'github.com' ? `https://github.com/${a.owner}/${a.name}/settings/keys` : null
}

/**
 * A change to another token sign-in: the other kind with its new token, or
 * another bot account, whose token is optional (the stored one is kept).
 */
export type SignInChange = { kind: 'pat' | 'machine_user'; username: string; token: string }

/** Whether the change keeps the kind, so the stored token may stay. */
export const keepsSignInKind = (r: Repo, c: SignInChange): boolean => c.kind === r.signIn

/** Why a sign-in change can't be sent yet, or null. */
export function signInChangeProblem(r: Repo, c: SignInChange): string | null {
  if (c.kind === r.signIn && c.kind === 'pat') return 'Choose the other way to sign in. To replace the token, type it in the form.'
  if (c.kind === r.signIn && c.username.trim() === (r.username ?? '')) return 'Type the new bot account, or choose the other way to sign in.'
  if (c.kind === 'machine_user' && !c.username.trim()) return "Add the bot account's user name."
  if (!c.token.trim() && !keepsSignInKind(r, c)) return 'Add the access token for the new sign-in.'
  if (c.token && !c.token.trim()) return 'The token is only spaces.'
  return null
}

/**
 * The body for a sign-in change. A new token goes to a secret named for
 * the new sign-in; Seal stores it, then the repository, and only then
 * removes the old secret, so a failure on the way keeps the old sign-in.
 * Another bot account with no new token keeps the secret it has.
 */
export function signInChangeBody(r: Repo, c: SignInChange): RepoBody {
  const token = c.token.trim()
  return {
    url: r.url,
    vcs_kind: r.vcsKind,
    credential: { kind: c.kind, vault_key: token ? vaultKeyFor(r.id, c.kind) : r.vaultKey, ...(c.kind === 'machine_user' ? { username: c.username.trim() } : {}) },
    ...(token ? { token } : {}),
  }
}

/**
 * Where the access check of one repository stands: running, answered (the
 * repository can or can't be read), or not checked at all (no answer, the
 * vault is locked).
 */
export type RepoCheckState =
  | { phase: 'checking' }
  | { phase: 'done'; result: RepoCheck }
  | { phase: 'failed'; error: ApiError }

/** The fixed sentence for each reason Seal could not read a repository. */
const CHECK_FAILURES: Record<string, (r: Repo) => string> = {
  'token-rejected': () => 'GitHub rejected the token. It may have expired or been revoked. Type a new token and save it.',
  'not-found': (r) => `GitHub shows no repository ${ownerName(r)} to this token. Check the owner and name, and that the token was given access to this repository.`,
  forbidden: () => 'The token can see this repository but not read its files. A fine-grained token needs Contents: read; a classic token needs the repo scope.',
  'sso-required': () => 'This organization uses single sign-on. Authorize the token for the organization on GitHub, then test again.',
  'rate-limited': () => 'GitHub is limiting requests for this token. Wait a minute, then test again.',
  moved: () => 'GitHub says this repository has moved. Check the owner and name.',
  'host-error': () => 'GitHub had a problem answering. Try again later.',
  'unexpected-answer': () => 'The answer from github.com was not a Git repository. A proxy or network login page may be in the way.',
  unreachable: () => 'Seal could not reach github.com from this machine. Check its network connection.',
  'timed-out': () => 'GitHub did not answer within 10 seconds. Try again.',
  'secret-missing': (r) => `The stored token ${r.vaultKey} is not in the vault. Type the token again and save it.`,
  'key-not-accepted': () => "GitHub did not let this key read the repository. Check that the public key is added under the repository's Deploy keys.",
  unsupported: () => "Seal can't check this address. Only https://github.com repositories can be checked.",
}

function ownerName(r: Repo): string {
  const a = splitAddress(r.url)
  return a ? `${a.owner}/${a.name}` : r.id
}

/** Why Seal could not read the repository, worded only from the cause code and what the page already knows. */
export const checkFailureSentence = (cause: string, r: Repo): string =>
  (Object.prototype.hasOwnProperty.call(CHECK_FAILURES, cause) ? CHECK_FAILURES[cause]?.(r) : undefined) ?? 'Seal could not check this repository.'

/** The detail of a passed check: how long it took and how Seal signed in. */
export const checkPassDetail = (c: Extract<RepoCheck, { ok: true }>): string =>
  `${c.latencyMs} ms · over ${c.how === 'ssh' ? 'SSH' : 'HTTPS'}`

/** The list row's short word for the last check, or null when there is none to show. */
export function checkPill(state: RepoCheckState | undefined): { text: string; tone: Tone } | null {
  if (!state || state.phase === 'failed') return null
  if (state.phase === 'checking') return { text: 'Checking…', tone: 'plain' }
  return state.result.ok ? { text: 'Can read', tone: 'ok' } : { text: "Can't read", tone: 'bad' }
}

/** Why Test access can't run for this form now, or null. It always uses what is saved. */
export function checkBlocked(r: Repo, f: RepoForm): string | null {
  if (f.token !== '') return 'Test access uses the saved token. Save the new token first.'
  if (urlFor(r, f) !== r.url) return 'Test access uses the saved address. Save the change first.'
  return null
}

const refused = (message: string): Result<never> => ({ ok: false, error: { kind: 'refused', message } })

/** The Repositories page. A token passes through `create` or `save` once and is never kept. */
export function createReposPage(ports: Ports) {
  const list = createItemList(() => listRepos(ports), (r: Repo) => r.id)
  const selection = createSelection(ports.tabStore, 'repositories')
  const find = (id: string) => (list.get().data ?? []).find((r) => r.id === id)
  // Whether this server changes a sign-in without ever leaving the repository without one; read once, when asked.
  const signInChange = createStore<'unknown' | 'offered' | 'not-offered'>('unknown')
  let asked = false
  // The names of stored secrets, offered as a token instead of pasting one; read once, when asked.
  const secretNames = createStore<string[]>([])
  let secretsAsked = false
  // The last access check of each repository, by id. Kept in the page only: nothing is stored.
  const checks = createStore<Readonly<Record<string, RepoCheckState>>>({})
  const setCheck = (id: string, c: RepoCheckState | null) => {
    const rest = Object.fromEntries(Object.entries(checks.get()).filter(([k]) => k !== id))
    checks.set(c === null ? rest : { ...rest, [id]: c })
  }
  /** Check the saved sign-in. A check already running for the repository is not started again. */
  async function check(id: string): Promise<void> {
    if (checks.get()[id]?.phase === 'checking') return
    setCheck(id, { phase: 'checking' })
    const r = await checkRepo(ports, id)
    setCheck(id, r.ok ? { phase: 'done', result: r.value } : { phase: 'failed', error: r.error })
  }
  return {
    list,
    selection,
    signInChange,
    secretNames,
    checks,
    check,
    /** Read the names of the stored secrets. None are offered when the vault can't be read. */
    loadSecretNames() {
      if (secretsAsked) return
      secretsAsked = true
      void listSecretNames(ports).then((r) => {
        if (r.ok) secretNames.set(r.value)
        else secretsAsked = false
      })
    },
    /** Find out whether a sign-in change is offered. Until known, and when the server doesn't say, it isn't. */
    checkSignInChange() {
      if (asked) return
      asked = true
      void getFeatures(ports).then((r) => {
        signInChange.set(r.ok && r.value.includes('repo-signin-safe') ? 'offered' : 'not-offered')
        if (!r.ok) asked = false
      })
    },
    /**
     * Switch a token repository to the other token sign-in, in one change.
     * Only sent when the server offers it; nothing is sent while the change
     * has a problem. The list then shows the repository as stored.
     */
    async changeSignIn(id: string, c: SignInChange): Promise<Result<Repo>> {
      if (signInChange.get() !== 'offered') return refused("This server can't change a sign-in safely.")
      const cur = find(id)
      if (!cur) return refused('This repository is no longer in the list.')
      const problem = signInChangeProblem(cur, c)
      if (problem) return refused(problem)
      const r = await updateRepo(ports, id, signInChangeBody(cur, c))
      if (r.ok) { list.put(r.value); void check(id) }
      else if (r.error.kind === 'unknown') await list.reload()
      return r
    },
    async create(f: NewRepoForm): Promise<Result<Repo>> {
      const problem = newRepoProblem(f, list.get().data ?? [])
      if (problem) return refused(problem)
      const r = await createRepo(ports, newRepoBody(f, list.get().data ?? []))
      if (r.ok || r.error.kind === 'unknown') await list.reload()
      if (r.ok) selection.choose({ kind: 'item', id: r.value.id })
      // A token can be checked right away. A deploy key can't pass before it is added on GitHub.
      if (r.ok && usesToken(f.signIn)) void check(r.value.id)
      return r
    },
    /** Save the form. With `base`, the version the form started from, a change made elsewhere since is refused. */
    async save(id: string, f: RepoForm, base?: Repo): Promise<Result<Repo>> {
      const cur = find(id)
      if (!cur) return refused('This repository is no longer in the list.')
      if (base && repoDrift(base, f, cur) === 'changed') return refused('This repository was changed elsewhere. Choose a version before saving.')
      const problem = repoChangeProblem(cur, f)
      if (problem) return refused(problem)
      const body = repoChangeBody(cur, f)
      const r = await updateRepo(ports, id, body)
      if (r.ok) list.put(r.value)
      else if (r.error.kind === 'unknown') await list.reload()
      // A token repository's new address or token is checked once it is saved; other saves keep the last result.
      if (r.ok && usesToken(cur.signIn) && (body.url !== cur.url || body.token !== undefined)) void check(id)
      return r
    },
    async remove(id: string): Promise<Result<null>> {
      const r = await deleteRepo(ports, id)
      if (r.ok || r.error.kind === 'unknown') await list.reload()
      if (r.ok) { selection.choose({ kind: 'none' }); setCheck(id, null) }
      return r
    },
  }
}

export type ReposPage = ReturnType<typeof createReposPage>
