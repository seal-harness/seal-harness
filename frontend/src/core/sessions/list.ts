import { harnessSessionIds } from '../harness/tabs'
import type { Lists, ParkingStatus, SessionInfo } from '../wire/session'
import { withinWindow, type HistoryWindow } from './history'
import type { SessionStatus } from './status'

export type SessionGroups = {
  /** Every session whose status is `active`, tab or not, in the order below. */
  active: SessionInfo[]
  /** The sessions waiting for a person, newest first. */
  needsYou: SessionInfo[]
  backlog: SessionInfo[]
  done: SessionInfo[]
  canceled: SessionInfo[]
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
 * The Active order: what needs a person on top, what is still working at
 * the bottom (it isn't waiting for anyone). Waiting for a person, then a
 * failed turn, then a reply not seen yet, then the rest; working last.
 */
const RANK: Record<SessionKind | 'unread', number> = { 'needs-you': 0, failed: 1, unread: 2, idle: 3, working: 4 }

/**
 * Sessions grouped for the list, by STATUS and only by status.
 *
 * `statusSections` is a total projection of the session space by status, so
 * every session the server sent is in exactly one section here — except the two
 * deliberate holes, both stated: a harness-held session is listed under its
 * harness instead (the Harnesses section, which is live and is the only in-app
 * link to the harness page), and a `/bg` session is not in `statusSections` at
 * all, so it never appears in the rail.
 *
 * A tab is a BADGE (`sessionTab`), never a section: that is what makes "mark a
 * tabbed session Done" move the row to Done rather than nowhere.
 *
 * `effective` supplies the optimistic status for a row whose change is still in
 * flight; without it "the row moves immediately" (requirement 4) has no
 * mechanism, because the server has not answered yet.
 */
export function groupSessions(
  l: Lists,
  isUnread: (s: SessionInfo) => boolean = () => false,
  effective: (s: SessionInfo) => ParkingStatus = (s) => s.sessionStatus ?? 'active',
): SessionGroups {
  const underHarness = harnessSessionIds(l)
  // Deduplicated by id, in the order the server sent the sections. A session
  // can legitimately appear in more than one wire section (statusSections
  // overlaps tabSessions/recentSessions by design), so the status projection is
  // the one that decides section membership.
  const seen = new Set<string>()
  const listed = (l.statusSections ?? [])
    .flatMap((g) => g.sessions)
    .filter((s) => !seen.has(s.id) && seen.add(s.id))
    .filter((s) => !underHarness.has(s.id))
  const rank = (s: SessionInfo) => {
    const kind = sessionKind(l, s.id)
    return RANK[kind === 'idle' && isUnread(s) ? 'unread' : kind]
  }
  const byStatus = (want: ParkingStatus) =>
    listed.filter((s) => effective(s) === want).sort(newestFirst)
  return {
    active: listed.filter((s) => effective(s) === 'active').sort((a, b) => rank(a) - rank(b) || newestFirst(a, b)),
    needsYou: listed.filter((s) => sessionKind(l, s.id) === 'needs-you').sort(newestFirst),
    backlog: byStatus('backlog'),
    done: byStatus('done'),
    canceled: byStatus('canceled'),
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

/**
 * True when there isn't a single session yet.
 *
 * Counts `statusSections`, not the legacy buckets: a person whose only sessions
 * are parked would otherwise be told "Setup is complete. Every session starts
 * here" — which is false, and hides the very rows they came to find.
 */
export function noSessions(l: Lists): boolean {
  const sections = l.statusSections ?? []
  if (sections.length > 0) return sections.every((g) => g.sessions.length === 0)
  return l.tabSessions.length + l.recentSessions.length + l.archivedSessions.length === 0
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

/**
 * The groups as the history window leaves them.
 *
 * The window governs `active` (the sessions without a tab), `done` and
 * `canceled`, by the same rule in all three — uniformity is the point: a tabbed
 * Done session stays listed under Done at every setting, because its tab badge
 * says it is still open and its section says where it is parked, and CLOSING
 * THE TAB is the lever that lets the window thin it.
 *
 * It NEVER governs `backlog` (not decaying is what Backlog is for) and never
 * `needsYou` (an ordering aid, not a section).
 *
 * `tabbed` has to be passed in: tab presence is not on `SessionInfo` at all — it
 * lives on `Lists.tabs`, which this function never sees. The other half of
 * `keep` needs no parameter, because `SessionGroups.needsYou` already holds it.
 * That distinction is why this signature is satisfiable.
 */
export function visible(
  g: SessionGroups,
  w: HistoryWindow,
  now: number,
  tabbed: ReadonlySet<string>,
): SessionGroups {
  if (w === 'all') return g
  const keep = new Set([...tabbed, ...g.needsYou.map((s) => s.id)])
  const shown = (rows: SessionInfo[]) => rows.filter((s) => keep.has(s.id) || withinWindow(w, now, s.lastActive))
  return {
    active: shown(g.active),
    // Never filtered: see above.
    needsYou: g.needsYou,
    backlog: g.backlog,
    done: shown(g.done),
    canceled: shown(g.canceled),
  }
}
