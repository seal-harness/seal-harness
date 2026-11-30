import type { Lists, SessionInfo } from '../wire/session'

export type SessionGroups = { needsYou: SessionInfo[]; working: SessionInfo[]; idle: SessionInfo[]; archived: SessionInfo[] }

const newestFirst = (a: SessionInfo, b: SessionInfo) => Date.parse(b.lastActive) - Date.parse(a.lastActive)

/** Sessions grouped by what they need, each group newest first; a session is in one group. */
export function groupSessions(l: Lists): SessionGroups {
  const seen = new Set<string>()
  const open = [...l.tabSessions, ...l.recentSessions].filter((s) => !seen.has(s.id) && seen.add(s.id))
  const needsYou = new Set(l.needsYouSessionIds)
  const working = new Set(l.thinkingSessionIds)
  return {
    needsYou: open.filter((s) => needsYou.has(s.id)).sort(newestFirst),
    working: open.filter((s) => !needsYou.has(s.id) && working.has(s.id)).sort(newestFirst),
    idle: open.filter((s) => !needsYou.has(s.id) && !working.has(s.id)).sort(newestFirst),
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

/** True when there isn't a single session yet, archived ones included. */
export function noSessions(l: Lists): boolean {
  return l.tabSessions.length + l.recentSessions.length + l.archivedSessions.length === 0
}

/** Whether the session is in the Archived group of the lists. */
export function isArchived(l: Lists, id: string): boolean {
  return groupSessions(l).archived.some((s) => s.id === id)
}
