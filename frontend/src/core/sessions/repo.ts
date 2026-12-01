/**
 * The repository a new session starts with: the same checks Seal makes
 * before it clones, so a wrong address or branch is caught before any
 * session is made, and the addresses to suggest.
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

/** Addresses to offer: the repositories set up in Settings first, then the ones used before, each once. */
export function repoSuggestions(registered: readonly string[], history: readonly string[]): string[] {
  const out: string[] = []
  for (const u of [...registered, ...history]) {
    const t = u.trim()
    if (t !== '' && !out.includes(t)) out.push(t)
  }
  return out
}
