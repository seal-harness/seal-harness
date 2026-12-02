/**
 * The repository a new session starts with: the same checks Seal makes
 * before it clones, so a wrong address or branch is caught before any
 * session is made, and the repositories to offer.
 */

/** Characters Seal refuses in a repository address. */
const FORBIDDEN_IN_ADDRESS = ';`$\\"\'|\n\r&<>(){}*?[]#!~'

const SCHEMES = ['https://', 'http://', 'git://', 'ssh://']

/** `user@host:path`, as Seal reads it. */
function isScpStyle(url: string): boolean {
  const at = url.indexOf('@')
  if (at <= 0) return false
  const user = url.slice(0, at)
  const afterAt = url.slice(at + 1)
  return afterAt.includes(':') && !afterAt.startsWith(':') && !user.startsWith('/')
}

/** Why Seal would refuse this repository address, or null when it would take it. */
export function repoProblem(raw: string): string | null {
  const url = raw.trim()
  if (url === '') return 'Enter the address of a git repository.'
  if (!SCHEMES.some((s) => url.startsWith(s)) && !isScpStyle(url)) {
    return 'The address must start with https://, http://, git:// or ssh://, or be like git@host:owner/repo.'
  }
  const bad = [...url].find((c) => FORBIDDEN_IN_ADDRESS.includes(c))
  if (bad !== undefined) return `The address can't contain ${bad === '\n' || bad === '\r' ? 'a line break' : bad}.`
  return null
}

const isControl = (c: string) => {
  const n = c.codePointAt(0) ?? 0
  return n < 0x20 || (n >= 0x7f && n <= 0x9f)
}

/** Why Seal would refuse this branch name, or null when it would take it. A blank name means the default branch. */
export function branchProblem(raw: string): string | null {
  const b = raw.trim()
  if (b === '') return null
  if (b === 'HEAD') return 'The branch can\'t be HEAD; name a branch or tag.'
  if (b.startsWith('-')) return 'The branch can\'t start with -.'
  if ([...b].some((c) => ' ~^:?*[\\'.includes(c) || isControl(c))) return 'The branch can\'t contain spaces or any of ~ ^ : ? * [ \\.'
  if (b.includes('..')) return 'The branch can\'t contain two dots in a row.'
  if (b.includes('@{')) return 'The branch can\'t contain @{.'
  if (b.startsWith('/') || b.endsWith('/')) return 'The branch can\'t start or end with /.'
  if (b.includes('//')) return 'The branch can\'t contain //.'
  if (b.endsWith('.')) return 'The branch can\'t end with a dot.'
  if (b.endsWith('.lock')) return 'The branch can\'t end with .lock.'
  return null
}

/** A repository set up in Settings: its name there and its address. */
export type RegisteredRepo = { id: string; url: string }

/** What the repository box knows. */
export type RepoFacts = {
  /** The repositories set up in Settings, in their order. */
  registered: readonly RegisteredRepo[]
  /** Addresses sessions were started with before, most recent first. */
  history: readonly string[]
  /** The repositories from Settings are still being read. */
  loading?: boolean
  /** The repositories from Settings could not be read. */
  failed?: boolean
}

export type RepoRow =
  | { kind: 'none'; text: string }
  | { kind: 'heading'; text: string }
  | { kind: 'registered'; url: string; text: string; where: string }
  | { kind: 'history'; url: string; text: string }
  | { kind: 'typed'; url: string; text: string }
  | { kind: 'note'; text: string }

export const NO_REPOSITORY = 'No repository'

/** Where a repository lives, for a person: the host and path, without the scheme, sign-in or .git. */
export function repoWhere(url: string): string {
  let t = url.trim().replace(/^[a-z][a-z0-9+.-]*:\/\//i, '')
  const at = t.indexOf('@')
  const slash = t.indexOf('/')
  if (at >= 0 && (slash < 0 || at < slash)) t = t.slice(at + 1)
  // git@host:owner/repo reads as host/owner/repo.
  if (!url.includes('://')) t = t.replace(':', '/')
  return t.replace(/\/+$/, '').replace(/\.git$/, '')
}

/** What the box shows for a chosen address: the name from Settings when it has one, else the address. */
export function repoLabel(f: Pick<RepoFacts, 'registered'>, url: string): string {
  const t = url.trim()
  return f.registered.find((r) => r.url === t)?.id ?? t
}

/** The address the text in the box stands for: a name from Settings is its address; anything else is taken as typed. */
export function resolveRepo(f: Pick<RepoFacts, 'registered'>, text: string): string {
  const t = text.trim()
  return f.registered.find((r) => r.id === t)?.url ?? t
}

/**
 * The list under the repository box. While the box is empty or still shows
 * the current choice, everything: No repository, the repositories from
 * Settings by name, then the addresses used before. Once something is typed,
 * the ones whose name or address contain it, then the address as typed when
 * Seal would take it.
 */
export function repoRows(f: RepoFacts, query: string, current: string): RepoRow[] {
  const q = query.trim()
  const all = q === '' || (current.trim() !== '' && q === repoLabel(f, current))
  const lower = q.toLowerCase()
  const matches = (...texts: string[]) => all || texts.some((t) => t.toLowerCase().includes(lower))
  const rows: RepoRow[] = [{ kind: 'none', text: NO_REPOSITORY }]
  const registered = f.registered.filter((r) => matches(r.id, r.url))
  if (registered.length > 0) {
    rows.push({ kind: 'heading', text: 'From Settings' })
    for (const r of registered) rows.push({ kind: 'registered', url: r.url, text: r.id, where: repoWhere(r.url) })
  }
  const before: string[] = []
  for (const u of f.history) {
    const t = u.trim()
    if (t !== '' && !before.includes(t) && !f.registered.some((r) => r.url === t)) before.push(t)
  }
  const used = before.filter((u) => matches(u))
  if (used.length > 0) {
    rows.push({ kind: 'heading', text: 'Used before' })
    for (const u of used) rows.push({ kind: 'history', url: u, text: u })
  }
  const known = f.registered.some((r) => r.id === q || r.url === q) || before.includes(q)
  if (!all && !known && repoProblem(q) === null) {
    rows.push({ kind: 'heading', text: 'Use the address as typed' })
    rows.push({ kind: 'typed', url: q, text: q })
  }
  if (f.failed) rows.push({ kind: 'note', text: "Seal couldn't list the repositories from Settings." })
  else if (f.loading) rows.push({ kind: 'note', text: 'Loading repositories…' })
  return rows
}
