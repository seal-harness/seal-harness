/** Every page of the new app, and the path each lives at. */
export type Route =
  | { page: 'start' }
  | { page: 'session'; id: string }
  /** A fork of session `id` not started yet: its first `at` conversation lines, and a message box. */
  | { page: 'fork'; id: string; at: number }
  /**
   * One sub-agent's own page, read-only: its transcript, what it cost and what
   * it reported, with no message box. `id` is the parent session, so the
   * breadcrumb back to it needs no second lookup.
   */
  | { page: 'child'; id: string; child: string }
  | { page: 'automation'; section?: AutomationSection }
  | { page: 'settings'; section?: SettingsSection }
  /** What Seal can see of its own parts right now. */
  | { page: 'status' }
  /** The host's files; `path` is absolute and already tidy. Without one the page opens the home folder. */
  | { page: 'files'; path?: string }
  /** The machines sessions run on. */
  | { page: 'machines' }
  /** One open harness (or raw shell) tab, by its place in the tab list. */
  | { page: 'harness'; index: number }
  /** The older `/tab/<n>` address of an open tab; it leads on to the tab's session or harness. */
  | { page: 'tab'; index: number }

export type AutomationSection = 'schedules' | 'channels'

export type SettingsSection = 'agents' | 'skills' | 'providers' | 'repositories' | 'secrets' | 'access' | 'attachments' | 'context' | 'appearance'

const SETTINGS: readonly SettingsSection[] = ['agents', 'skills', 'providers', 'repositories', 'secrets', 'access', 'attachments', 'context', 'appearance']

/** The older top-level paths (`/agents`, `/cron`, …) and where they live now. */
const OLD_SECTIONS: Record<string, Route> = {
  agents: { page: 'settings', section: 'agents' },
  skills: { page: 'settings', section: 'skills' },
  providers: { page: 'settings', section: 'providers' },
  repos: { page: 'settings', section: 'repositories' },
  secrets: { page: 'settings', section: 'secrets' },
  access: { page: 'settings', section: 'access' },
  channels: { page: 'automation', section: 'channels' },
  cron: { page: 'automation', section: 'schedules' },
}

function decode(part: string): string | null {
  try { return decodeURIComponent(part) } catch { return null }
}

/**
 * The absolute path named by a files address's segments, or null when one
 * would climb (`.` or `..`), hides a slash or a NUL, or can't be decoded.
 */
function filesPath(segments: string[], decoded = false): string | null {
  const names: string[] = []
  for (const s of segments) {
    const name = decoded ? s : decode(s)
    if (name === null || name === '' || name === '.' || name === '..' || name.includes('/') || name.includes('\0')) return null
    names.push(name)
  }
  return `/${names.join('/')}`
}

/**
 * The files page keeps its path in the query, `/files?path=/home/user`, as
 * the app always has: the gateway logs request paths, and a host path has no
 * place there.
 */
function queryFilesPath(search: string): string | null {
  const path = new URLSearchParams(search).get('path')
  return path?.startsWith('/') ? filesPath(path.split('/').filter(Boolean), true) : null
}

/** The route for a path (and its query, which only the files page uses). Unknown paths lead to the start page. */
export function parse(address: string, query = ''): Route {
  const at = address.indexOf('?')
  const path = at < 0 ? address : address.slice(0, at)
  const search = at < 0 ? query : address.slice(at)
  const parts = path.split('/').filter(Boolean)
  const [first, second, ...rest] = parts
  if (!first) return { page: 'start' }
  if (first === 'files') {
    if (path === '/files/') return { page: 'files', path: '/' }
    if (!second) {
      const old = queryFilesPath(search)
      return old === null ? { page: 'files' } : { page: 'files', path: old }
    }
    const p = filesPath(parts.slice(1))
    return p === null ? { page: 'files' } : { page: 'files', path: p }
  }
  const index = (n: string | undefined) => (n !== undefined && /^\d{1,6}$/.test(n) ? Number(n) : null)
  if (first === 'sessions' && second === 'harness' && rest.length === 1 && index(rest[0]) !== null) return { page: 'harness', index: index(rest[0])! }
  if ((first === 'harness' || first === 'tab') && rest.length === 0 && index(second) !== null) {
    return first === 'harness' ? { page: 'harness', index: index(second)! } : { page: 'tab', index: index(second)! }
  }
  if ((first === 'sessions' || first === 'session') && second && rest.length === 0) {
    const id = decode(second)
    return id ? { page: 'session', id } : { page: 'start' }
  }
  if (first === 'sessions' && second && rest.length === 2 && rest[0] === 'subagents') {
    const id = decode(second)
    const child = decode(rest[1]!)
    return id && child ? { page: 'child', id, child } : { page: 'start' }
  }
  if (first === 'sessions' && second && rest.length === 2 && rest[0] === 'fork' && /^\d+$/.test(rest[1]!)) {
    const id = decode(second)
    return id ? { page: 'fork', id, at: Number(rest[1]) } : { page: 'start' }
  }
  if (first === 'automation' && rest.length === 0) {
    if (!second) return { page: 'automation' }
    if (second === 'schedules' || second === 'channels') return { page: 'automation', section: second }
  }
  if (first === 'settings' && rest.length === 0) {
    if (!second) return { page: 'settings' }
    const section = SETTINGS.find((s) => s === second)
    if (section) return { page: 'settings', section }
  }
  if (first === 'status' && !second) return { page: 'status' }
  // The older address also opened the machines page at `/machines/<anything>`.
  if (first === 'machines') return { page: 'machines' }
  if (first === 'files' && !second) return { page: 'files' }
  return OLD_SECTIONS[first] ?? { page: 'start' }
}

/** The path for a route. */
export function format(route: Route): string {
  switch (route.page) {
    case 'start': return '/'
    case 'session': return `/sessions/${encodeURIComponent(route.id)}`
    case 'fork': return `/sessions/${encodeURIComponent(route.id)}/fork/${route.at}`
    case 'child': return `/sessions/${encodeURIComponent(route.id)}/subagents/${encodeURIComponent(route.child)}`
    case 'automation': return route.section ? `/automation/${route.section}` : '/automation'
    case 'settings': return route.section ? `/settings/${route.section}` : '/settings'
    case 'status': return '/status'
    case 'machines': return '/machines'
    case 'harness': return `/sessions/harness/${route.index}`
    case 'tab': return `/tab/${route.index}`
    case 'files':
      return route.path === undefined ? '/files' : `/files?${new URLSearchParams({ path: route.path }).toString()}`
  }
}

/**
 * The address to show instead of `pathname` + `search` for `route`, or null
 * when it is already the route's own. Other query words stay; on
 * the files page, the path moves into the query.
 */
export function normalAddress(route: Route, pathname: string, search: string): string | null {
  const [path = '/', own = ''] = format(route).split('?')
  if (route.page !== 'files') return path === pathname ? null : path + search
  const query = new URLSearchParams(search)
  query.delete('path')
  new URLSearchParams(own).forEach((v, k) => query.append(k, v))
  const want = query.size > 0 ? `?${query.toString()}` : ''
  return path === pathname && want === search ? null : path + want
}

/** Whether the session list sits beside this page: only where sessions are started or read. */
export function showsSessions(route: Route): boolean {
  return route.page === 'start' || route.page === 'session' || route.page === 'fork' || route.page === 'harness' || route.page === 'tab'
}

/**
 * Where the Sessions area leads after `route`: the session page open last
 * (or the start page), so leaving for another area and coming back keeps it.
 */
export function sessionsReturn(last: Route, route: Route): Route {
  return showsSessions(route) ? route : last
}
