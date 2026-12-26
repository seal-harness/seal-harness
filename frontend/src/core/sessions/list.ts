import { harnessSessionIds } from '../harness/tabs'
import type { Lists, SessionInfo } from '../wire/session'
import type { SessionStatus } from './status'

export type SessionGroups = {
  /** Open tabs, and any other session that waits for a person, works or failed; in the order below. */
  active: SessionInfo[]
  /** The sessions waiting for a person, newest first. */
  needsYou: SessionInfo[]
  /** Parked deliberately ("not now, but it is still mine"), newest first. */
  onHold: SessionInfo[]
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
 * within each rank. On hold: the sessions marked `on_hold`. Recent (the `idle`
 * field): the rest, newest first, including the Done and Abandoned ones, which
 * carry their own label. A session is listed once; one a harness works in is
 * listed under its harness — unless it is marked, because the mark outranks
 * the harness.
 */
export function groupSessions(l: Lists, isUnread: (s: SessionInfo) => boolean = () => false): SessionGroups {
  const seen = new Set<string>()
  const open = [...l.tabSessions, ...l.recentSessions].filter((s) => !seen.has(s.id) && seen.add(s.id))
  // The mark outranks the harness: the placement table puts Done/Abandoned in
  // Recent and On hold in On hold with no carve-out for a session a harness
  // works in, and constraint 1 says a session appears in exactly one section.
  // So the harness's set is filtered by the mark before it suppresses a row.
  // (A harness-run session has no Active-tabs row, so the only ways into this
  // state are a raw PUT …/mark or a harness adopting a marked session: the
  // rule is defensive correctness, not a flow a person drives from the rail.)
  const markOf = new Map(open.map((s) => [s.id, s.mark]))
  const underHarness = new Set([...harnessSessionIds(l)].filter((id) => markOf.get(id) === undefined || markOf.get(id) === 'active'))
  const listed = open.filter((s) => !underHarness.has(s.id))
  const inTab = new Set(l.tabSessions.map((s) => s.id))
  const rank = (s: SessionInfo) => {
    const kind = sessionKind(l, s.id)
    return RANK[kind === 'idle' && isUnread(s) ? 'unread' : kind]
  }
  // The routing rule comes before every existing rule, including "it has a
  // tab": a marked session is never in Active tabs merely because something
  // still points a tab at it.
  const isActive = (s: SessionInfo) => s.mark === 'active' && (inTab.has(s.id) || sessionKind(l, s.id) !== 'idle')
  // `needsYou` excludes marked sessions: leaving one there would make
  // Alt+Shift+↓ jump to a session with no visible row.
  const needing = listed.filter((s) => s.mark === 'active' && sessionKind(l, s.id) === 'needs-you')
  return {
    active: listed.filter(isActive).sort((a, b) => rank(a) - rank(b) || newestFirst(a, b)),
    needsYou: needing.sort(newestFirst),
    onHold: listed.filter((s) => s.mark === 'on_hold').sort(newestFirst),
    idle: listed
      .filter((s) => s.mark === 'done' || s.mark === 'abandoned' || (s.mark === 'active' && !isActive(s)))
      .sort(newestFirst),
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
