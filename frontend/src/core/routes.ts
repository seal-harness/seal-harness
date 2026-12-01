/** Every page of the new app, and the path each lives at. */
export type Route =
  | { page: 'start' }
  | { page: 'session'; id: string }
  /** A fork of session `id` not started yet: its first `at` conversation lines, and a message box. */
  | { page: 'fork'; id: string; at: number }
  | { page: 'automation'; section?: 'schedules' | 'channels' }
  /** `runsOf`: the runs page of that schedule. */
  | { page: 'automation'; section?: 'schedules' | 'channels'; runsOf?: string }
  | { page: 'settings'; section?: SettingsSection }
  | { page: 'problems'; section?: 'health' }

export type SettingsSection = 'agents' | 'skills' | 'providers' | 'repositories' | 'secrets' | 'access' | 'attachments'

const SETTINGS: readonly SettingsSection[] = ['agents', 'skills', 'providers', 'repositories', 'secrets', 'access', 'attachments']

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

/** The route for a path. Unknown paths lead to the start page. */
export function parse(path: string): Route {
  const parts = path.split('/').filter(Boolean)
  const [first, second, ...rest] = parts
  if (!first) return { page: 'start' }
  if ((first === 'sessions' || first === 'session') && second && rest.length === 0) {
    const id = decode(second)
    return id ? { page: 'session', id } : { page: 'start' }
  }
  if (first === 'sessions' && second && rest.length === 2 && rest[0] === 'fork' && /^\d+$/.test(rest[1]!)) {
    const id = decode(second)
    return id ? { page: 'fork', id, at: Number(rest[1]) } : { page: 'start' }
  if (first === 'automation' && second === 'schedules' && rest.length === 2 && rest[1] === 'runs') {
    const id = decode(rest[0]!)
    return id ? { page: 'automation', section: 'schedules', runsOf: id } : { page: 'start' }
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
  if (first === 'problems' && rest.length === 0) {
    if (!second) return { page: 'problems' }
    if (second === 'health') return { page: 'problems', section: 'health' }
  }
  return OLD_SECTIONS[first] ?? { page: 'start' }
}

/** The path for a route. */
export function format(route: Route): string {
  switch (route.page) {
    case 'start': return '/'
    case 'session': return `/sessions/${encodeURIComponent(route.id)}`
    case 'fork': return `/sessions/${encodeURIComponent(route.id)}/fork/${route.at}`
    case 'automation': return route.section ? `/automation/${route.section}` : '/automation'
    case 'automation':
      if (route.runsOf !== undefined) return `/automation/schedules/${encodeURIComponent(route.runsOf)}/runs`
      return route.section ? `/automation/${route.section}` : '/automation'
    case 'settings': return route.section ? `/settings/${route.section}` : '/settings'
    case 'problems': return route.section ? `/problems/${route.section}` : '/problems'
  }
}

/** Where today's app opens a session, and the switch to it. */
export function currentAppSession(id: string): string {
  return `/session/${encodeURIComponent(id)}?ui=old`
}
