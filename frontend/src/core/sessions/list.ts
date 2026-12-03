import { harnessSessionIds } from '../harness/tabs'
import type { Lists, SessionInfo } from '../wire/session'
import type { SessionStatus } from './status'

export type SessionGroups = {
  /** Open tabs, and any other session that waits for a person, works or failed; in the order below. */
  active: SessionInfo[]
  /** The sessions waiting for a person, newest first. */
  needsYou: SessionInfo[]
  idle: SessionInfo[]
  archived: SessionInfo[]
}

/** What a session is doing: waiting for a person comes before working, failed only when neither. */
export type SessionKind = 'needs-you' | 'working' | 'failed' | 'idle'

export function sessionKind(l: Lists, id: string): SessionKind {
  if (l.needsYouSessionIds.includes(id)) return 'needs-you'
  if (l.workingSessionIds.includes(id)) return 'working'
  if (l.failedSessionIds?.includes(id)) return 'failed'
  return 'idle'
}

const newestFirst = (a: SessionInfo, b: SessionInfo) => Date.parse(b.lastActive) - Date.parse(a.lastActive)

/**
 * The Active tabs order: what needs a person on top, what is still working at
 * the bottom (it isn't waiting for anyone). Waiting for a person, then a
 * failed turn, then a reply not seen yet, then the rest; working last.
 */
const RANK: Record<SessionKind | 'unread', number> = { 'needs-you': 0, failed: 1, unread: 2, idle: 3, working: 4 }

/**
 * Sessions grouped for the list. Active tabs: the open tabs, and any session
 * that waits for a person, works or failed, ranked as above and newest first
 * within each rank. Idle: the rest, newest first. A session is listed once;
 * one a harness works in is listed under its harness in the Harnesses group.
 */
export function groupSessions(l: Lists, isUnread: (s: SessionInfo) => boolean = () => false): SessionGroups {
  const seen = new Set<string>()
  const open = [...l.tabSessions, ...l.recentSessions].filter((s) => !seen.has(s.id) && seen.add(s.id))
  const underHarness = harnessSessionIds(l)
  const listed = open.filter((s) => !underHarness.has(s.id))
  const inTab = new Set(l.tabSessions.map((s) => s.id))
  const rank = (s: SessionInfo) => {
    const kind = sessionKind(l, s.id)
    return RANK[kind === 'idle' && isUnread(s) ? 'unread' : kind]
  }
  const isActive = (s: SessionInfo) => inTab.has(s.id) || sessionKind(l, s.id) !== 'idle'
  return {
    active: listed.filter(isActive).sort((a, b) => rank(a) - rank(b) || newestFirst(a, b)),
    needsYou: listed.filter((s) => sessionKind(l, s.id) === 'needs-you').sort(newestFirst),
    idle: listed.filter((s) => !isActive(s)).sort(newestFirst),
    archived: l.archivedSessions.filter((s) => !seen.has(s.id)).sort(newestFirst),
  }
}

function repoName(url: string | null): string {
  return url?.replace(/\.git$/, '').split(/[/:]/).filter(Boolean).pop() ?? ''
}

/** Where a session came from, its repository, and the machine it runs on. */
export function originParts(s: SessionInfo): { from: string; web: boolean; repo: string; machine: string | null } {
  const ch = s.channel
  const web = !ch || ch === 'web'
  const from = !ch || ch === 'web' ? 'Web'
    : `${ch[0]!.toUpperCase()}${ch.slice(1)}${s.channelUserId ? `: ${s.channelUserId}` : ''}`
  return { from, web, repo: repoName(s.repoUrl), machine: s.machine ?? null }
}

/** Where a session came from, and its repository; the machine too when it isn't this one (`local`). */
export function sessionOrigin(s: SessionInfo): string {
  const o = originParts(s)
  return [o.from, o.repo, o.machine && o.machine !== 'local' ? `on ${o.machine}` : ''].filter(Boolean).join(' · ')
}

/** Who started a session, its agent, its repository and its machine, in one line. */
export function startedText(s: SessionInfo): string {
  const o = originParts(s)
  const by = o.web ? 'Started in the web app' : s.channel === 'agent' ? 'Started by an agent' : `Started from ${o.from}`
  return [by, s.agent, o.repo, o.machine ? `on ${o.machine}` : ''].filter(Boolean).join(' · ')
}

/** True when there isn't a single session yet, archived ones included. */
export function noSessions(l: Lists): boolean {
  return l.tabSessions.length + l.recentSessions.length + l.archivedSessions.length === 0
}

/** Whether the session is in the Archived group of the lists. */
export function isArchived(l: Lists, id: string): boolean {
  return groupSessions(l).archived.some((s) => s.id === id)
}

/**
 * An idle session shows what the server lists it as, also after a reload:
 * waiting for a person (a question that outlived a restart of Seal), else failed.
 */
export function markListed(status: SessionStatus, l: Lists, id: string): SessionStatus {
  if (status.state.s !== 'idle' || status.waiting > 0) return status
  if (l.needsYouSessionIds.includes(id)) return { ...status, waiting: 1 }
  return l.failedSessionIds?.includes(id) ? { ...status, state: { s: 'failed' } } : status
}
