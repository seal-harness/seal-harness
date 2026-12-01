/** Every page of the new app, and the path each lives at. */
export type Route =
  | { page: 'start' }
  | { page: 'session'; id: string }
  /** A fork of session `id` not started yet: its first `at` conversation lines, and a message box. */
  | { page: 'fork'; id: string; at: number }
  | { page: 'automation'; section?: 'schedules' | 'channels' }
  | { page: 'settings'; section?: SettingsSection }
  /** Whether the parts of Seal are working now. */
  | { page: 'health' }
  /** The host's files; `path` is absolute and already tidy. Without one the page opens the home folder. */
  | { page: 'files'; path?: string }

export type SettingsSection = 'agents' | 'skills' | 'providers' | 'repositories' | 'secrets' | 'access' | 'attachments' | 'appearance'

const SETTINGS: readonly SettingsSection[] = ['agents', 'skills', 'providers', 'repositories', 'secrets', 'access', 'attachments', 'appearance']

/** Today's app's top-level paths and where they live now. */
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
function filesPath(segments: string[]): string | null {
  const names: string[] = []
  for (const s of segments) {
    const name = decode(s)
    if (name === null || name === '' || name === '.' || name === '..' || name.includes('/') || name.includes('\0')) return null
    names.push(name)
  }
  return `/${names.join('/')}`
}

/** Today's app keeps the files path in the query: `/files?path=/home/rs`. */
function oldFilesPath(search: string): string | null {
  const path = new URLSearchParams(search).get('path')
  return path?.startsWith('/') ? filesPath(path.split('/').filter(Boolean)) : null
}

/** The route for a path (and its query, which only today's files address uses). Unknown paths lead to the start page. */
export function parse(path: string, search = ''): Route {
  const parts = path.split('/').filter(Boolean)
  const [first, second, ...rest] = parts
  if (!first) return { page: 'start' }
  if (first === 'files') {
    if (path === '/files/') return { page: 'files', path: '/' }
    if (!second) {
      const old = oldFilesPath(search)
      return old === null ? { page: 'files' } : { page: 'files', path: old }
    }
    const p = filesPath(parts.slice(1))
    return p === null ? { page: 'files' } : { page: 'files', path: p }
  }
  if ((first === 'sessions' || first === 'session') && second && rest.length === 0) {
    const id = decode(second)
    return id ? { page: 'session', id } : { page: 'start' }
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
  if (first === 'health' && !second) return { page: 'health' }
  return OLD_SECTIONS[first] ?? { page: 'start' }
}

/** The path for a route. */
export function format(route: Route): string {
  switch (route.page) {
    case 'start': return '/'
    case 'session': return `/sessions/${encodeURIComponent(route.id)}`
    case 'fork': return `/sessions/${encodeURIComponent(route.id)}/fork/${route.at}`
    case 'automation': return route.section ? `/automation/${route.section}` : '/automation'
    case 'settings': return route.section ? `/settings/${route.section}` : '/settings'
    case 'health': return '/health'
    case 'files':
      if (route.path === undefined) return '/files'
      // Always a closing slash: the gateway answers a last name like `logo.png` with a file of its own, not the app.
      return `/files/${route.path.split('/').filter(Boolean).map((n) => `${encodeURIComponent(n)}/`).join('')}`
  }
}

/** Where today's app opens a session, and the switch to it. */
export function currentAppSession(id: string): string {
  return `/session/${encodeURIComponent(id)}?ui=old`
}
