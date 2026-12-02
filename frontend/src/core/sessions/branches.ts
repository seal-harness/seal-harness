import type { Result } from '../api/client'
import type { Repo, RepoBranches } from '../api/repos'
import { checkFailureSentence } from '../settings/repos'
import { createStore, type Store } from '../store'
import { branchProblem } from './repo'

/**
 * The branches the new-session page offers. Seal can list them only for a
 * repository from Settings that signs in with a token (or a bot account's):
 * it reads them from the same answer its access check reads. A deploy-key
 * repository, or an address typed in, gets the default and a typed name.
 */

/** The repository fields this needs. */
export type BranchRepo = Pick<Repo, 'id' | 'url' | 'signIn' | 'vaultKey'>

/** Whether to ask Seal for the branches of the chosen address, and why not. */
export type BranchSource =
  | { kind: 'ask'; repo: BranchRepo }
  | { kind: 'none'; why: 'address' | 'deploy-key' }

export function branchesFrom(registered: readonly BranchRepo[], url: string): BranchSource {
  const t = url.trim()
  const r = t === '' ? undefined : registered.find((x) => x.url === t)
  if (!r) return { kind: 'none', why: 'address' }
  if (r.signIn === 'deploy_key') return { kind: 'none', why: 'deploy-key' }
  return { kind: 'ask', repo: r }
}

/** What the branch box knows. A failure's cause is the access check's code; null when the request itself failed. */
export type BranchList =
  | { phase: 'none'; why: 'address' | 'deploy-key' }
  | { phase: 'loading' }
  | { phase: 'ready'; branches: string[]; defaultBranch: string | null; truncated: boolean }
  | { phase: 'failed'; cause: null }
  | { phase: 'failed'; cause: string; repo: BranchRepo }

export type BranchRow =
  | { kind: 'default'; text: string }
  | { kind: 'heading'; text: string }
  | { kind: 'branch'; name: string; text: string }
  | { kind: 'typed'; name: string; text: string }
  | { kind: 'note'; text: string }

/** What the empty box says: the default branch, by name once Seal knows it. */
export function branchPlaceholder(list: BranchList): string {
  return list.phase === 'ready' && list.defaultBranch ? `Default (${list.defaultBranch})` : 'Default'
}

function failureNote(list: Extract<BranchList, { phase: 'failed' }>): string {
  if (list.cause === null) return "Seal couldn't list the branches. You can still type a name."
  if (list.cause === 'vault-locked') return "Seal couldn't list the branches: the vault is locked. You can still type a name."
  return `Seal couldn't list the branches: ${checkFailureSentence(list.cause, { ...list.repo, vcsKind: 'github', username: null, publicKey: null })}`
}

/**
 * The list under the branch box: the default branch, then the branches
 * (all of them while the box is empty or shows the current choice, else
 * those containing the text), then the name as typed when Seal would take
 * it, then a note on how the listing went.
 */
export function branchRows(list: BranchList, query: string, current: string): BranchRow[] {
  const q = query.trim()
  const all = q === '' || (current.trim() !== '' && q === current.trim())
  const rows: BranchRow[] = [{ kind: 'default', text: branchPlaceholder(list) }]
  const known = list.phase === 'ready' ? list.branches : []
  const shown = all ? known : known.filter((b) => b.toLowerCase().includes(q.toLowerCase()))
  if (shown.length > 0) {
    rows.push({ kind: 'heading', text: 'Branches' })
    for (const b of shown) rows.push({ kind: 'branch', name: b, text: b })
  }
  if (!all && !known.includes(q) && branchProblem(q) === null) {
    rows.push({ kind: 'heading', text: 'Use the name as typed' })
    rows.push({ kind: 'typed', name: q, text: q })
  }
  if (list.phase === 'loading') rows.push({ kind: 'note', text: 'Loading branches…' })
  else if (list.phase === 'failed') rows.push({ kind: 'note', text: failureNote(list) })
  else if (list.phase === 'none' && list.why === 'deploy-key') rows.push({ kind: 'note', text: 'Seal lists branches only for repositories that sign in with a token. Type a name.' })
  else if (list.phase === 'ready' && list.truncated) rows.push({ kind: 'note', text: `Only the first ${list.branches.length} branches are listed. Type the name of any other.` })
  else if (list.phase === 'ready' && list.branches.length === 0) rows.push({ kind: 'note', text: 'The repository has no branches yet.' })
  return rows
}

/**
 * Loads the branches of the repository shown, once per pick: showing the
 * same repository again asks again only after a failure, and an answer for
 * a repository no longer shown is dropped. Nothing is re-read on a timer.
 */
export function createBranchLoader(fetch: (id: string) => Promise<Result<RepoBranches>>): Store<BranchList> & { show(source: BranchSource): void } {
  const store = createStore<BranchList>({ phase: 'none', why: 'address' })
  let shownId: string | null = null
  let latest = 0
  const show = (source: BranchSource) => {
    if (source.kind === 'none') {
      shownId = null
      latest++
      const now = store.get()
      if (!(now.phase === 'none' && now.why === source.why)) store.set({ phase: 'none', why: source.why })
      return
    }
    const repo = source.repo
    if (shownId === repo.id && store.get().phase !== 'failed') return
    shownId = repo.id
    const mine = ++latest
    store.set({ phase: 'loading' })
    void fetch(repo.id).then((r) => {
      if (mine !== latest) return
      if (r.ok) {
        const v = r.value
        store.set(v.ok ? { phase: 'ready', branches: v.branches, defaultBranch: v.defaultBranch, truncated: v.truncated } : { phase: 'failed', cause: v.cause, repo })
      } else {
        store.set(r.error.code === 'vault_locked' ? { phase: 'failed', cause: 'vault-locked', repo } : { phase: 'failed', cause: null })
      }
    })
  }
  return { get: store.get, subscribe: store.subscribe, show }
}
