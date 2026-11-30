import type { Lists, SessionInfo } from '../wire/session'

export type SessionGroups = { working: SessionInfo[]; idle: SessionInfo[]; archived: SessionInfo[] }

const newestFirst = (a: SessionInfo, b: SessionInfo) => Date.parse(b.lastActive) - Date.parse(a.lastActive)

/** Sessions grouped by what they are doing, each group newest first. */
export function groupSessions(l: Lists): SessionGroups {
  const seen = new Set<string>()
  const open = [...l.tabSessions, ...l.recentSessions].filter((s) => !seen.has(s.id) && seen.add(s.id))
  const working = new Set(l.thinkingSessionIds)
  return {
    working: open.filter((s) => working.has(s.id)).sort(newestFirst),
    idle: open.filter((s) => !working.has(s.id)).sort(newestFirst),
    archived: l.archivedSessions.filter((s) => !seen.has(s.id)).sort(newestFirst),
  }
}

function repoName(url: string | null): string {
  return url?.replace(/\.git$/, '').split(/[/:]/).filter(Boolean).pop() ?? ''
}

/** Where a session came from, and its repository. */
export function sessionOrigin(s: SessionInfo): string {
  const from = !s.channel || s.channel === 'web' ? 'Web app'
    : `${s.channel[0]!.toUpperCase()}${s.channel.slice(1)}${s.channelUserId ? `: ${s.channelUserId}` : ''}`
  return [from, repoName(s.repoUrl)].filter(Boolean).join(' · ')
}
