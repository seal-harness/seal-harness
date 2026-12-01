import { harnessSessionIds } from '../harness/tabs'
import type { Lists, SessionInfo } from '../wire/session'
import type { SessionStatus } from './status'

export type SessionGroups = { needsYou: SessionInfo[]; working: SessionInfo[]; failed: SessionInfo[]; idle: SessionInfo[]; archived: SessionInfo[] }

const newestFirst = (a: SessionInfo, b: SessionInfo) => Date.parse(b.lastActive) - Date.parse(a.lastActive)

/**
 * Sessions grouped by what they need, each group newest first; a session is
 * in one group. A session is in Failed while its most recent turn failed, as
 * the server says; waiting for a person or working comes first. A session a
 * harness works in is listed once, under its harness in the Harnesses group.
 */
export function groupSessions(l: Lists): SessionGroups {
  const seen = new Set<string>()
  const open = [...l.tabSessions, ...l.recentSessions].filter((s) => !seen.has(s.id) && seen.add(s.id))
  const underHarness = harnessSessionIds(l)
  const listed = open.filter((s) => !underHarness.has(s.id))
  const needsYou = new Set(l.needsYouSessionIds)
  const working = new Set(l.thinkingSessionIds)
  const failed = new Set(l.failedSessionIds ?? [])
  const busy = (s: SessionInfo) => needsYou.has(s.id) || working.has(s.id)
  return {
    needsYou: listed.filter((s) => needsYou.has(s.id)).sort(newestFirst),
    working: listed.filter((s) => !needsYou.has(s.id) && working.has(s.id)).sort(newestFirst),
    failed: listed.filter((s) => !busy(s) && failed.has(s.id)).sort(newestFirst),
    idle: listed.filter((s) => !busy(s) && !failed.has(s.id)).sort(newestFirst),
    archived: l.archivedSessions.filter((s) => !seen.has(s.id)).sort(newestFirst),
  }
}

function repoName(url: string | null): string {
  return url?.replace(/\.git$/, '').split(/[/:]/).filter(Boolean).pop() ?? ''
}

/** Where a session came from, its repository, and the machine it runs on. */
export function originParts(s: SessionInfo): { from: string; repo: string; machine: string | null } {
  const from = !s.channel || s.channel === 'web' ? 'Web app'
    : `${s.channel[0]!.toUpperCase()}${s.channel.slice(1)}${s.channelUserId ? `: ${s.channelUserId}` : ''}`
  return { from, repo: repoName(s.repoUrl), machine: s.machine ?? null }
}

/** Where a session came from, and its repository; the machine too when it isn't this one (`local`). */
export function sessionOrigin(s: SessionInfo): string {
  const o = originParts(s)
  return [o.from, o.repo, o.machine && o.machine !== 'local' ? `on ${o.machine}` : ''].filter(Boolean).join(' · ')
}

/** True when there isn't a single session yet, archived ones included. */
export function noSessions(l: Lists): boolean {
  return l.tabSessions.length + l.recentSessions.length + l.archivedSessions.length === 0
}

/** Whether the session is in the Archived group of the lists. */
export function isArchived(l: Lists, id: string): boolean {
  return groupSessions(l).archived.some((s) => s.id === id)
}

/** An idle session the server lists as failed stays marked failed, also after a reload. */
export function markFailed(status: SessionStatus, l: Lists, id: string): SessionStatus {
  const listed = l.failedSessionIds?.includes(id) ?? false
  return listed && status.state.s === 'idle' && status.waiting === 0 ? { ...status, state: { s: 'failed' } } : status
}
