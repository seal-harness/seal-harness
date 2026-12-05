import { arr, nullable, num, obj, str, type Decoder } from '../decode'

/**
 * The four words a person can set on a session row: `active` (the working set,
 * the default), `backlog` (parked on purpose), `done`, `canceled`.
 *
 * Named `ParkingStatus` to keep it distinct from `core/sessions/status.ts`'s
 * `SessionStatus`, which is a session's RUN state (idle/working/…). One is what
 * a person says about a session; the other is what the session is doing.
 */
export type ParkingStatus = 'active' | 'backlog' | 'done' | 'canceled'

/** One session as the gateway lists it. */
export type SessionInfo = {
  id: string
  agent: string | null
  model: string
  runtime: string
  channel: string | null
  channelUserId: string | null
  repoUrl: string | null
  description: string | null
  autoSummary: string | null
  firstMessageSnippet: string | null
  createdAt: string
  /** When something last happened in the session. */
  lastActive: string
  /** The size of the last request; not a total. */
  tokensUsed: number | null
  /** Tokens used by every reply so far; null when no reply said. */
  tokensTotal: number | null
  /** The newest request, reply or turn failure (tool steps not counted); null when there is none. */
  lastEntryId: string | null
  lastEntryAt: string | null
  /** The session this one was forked from; null when it wasn't. */
  branchedFrom?: string | null
  /** The machine the session runs on (`local` is this one); null from a server that doesn't say. */
  machine?: string | null
  /** Whether Seal adds its guidance and skills to the agent's prompt; absent from a server that doesn't say. */
  sealFrontMatter?: boolean
  /** The name of the one-off agent file the session uses instead of an agent; null when none. */
  agentFile?: string | null
  /**
   * The status a person set on the session; absent from a server that predates
   * statuses, in which case the decoder fills in `active`.
   */
  sessionStatus?: ParkingStatus
}

export const sessionInfo: Decoder<SessionInfo> = obj({
  id: str,
  agent: nullable(str),
  model: str,
  runtime: str,
  channel: nullable(str),
  channelUserId: nullable(str),
  repoUrl: nullable(str),
  description: nullable(str),
  autoSummary: nullable(str),
  firstMessageSnippet: nullable(str),
  createdAt: str,
  lastActive: str,
  tokensUsed: nullable(num),
  tokensTotal: nullable(num),
  lastEntryId: nullable(str),
  lastEntryAt: nullable(str),
  branchedFrom: nullable(str),
  machine: nullable(str),
  sealFrontMatter: (v) => v !== false,
  agentFile: nullable(str),
  sessionStatus: (v) => parkingStatus(v) ?? 'active',
})

/** The status the gateway sent, or null for a word (and a server) that has none. */
function parkingStatus(v: unknown): ParkingStatus | null {
  return v === 'active' || v === 'backlog' || v === 'done' || v === 'canceled' ? v : null
}

/**
 * One open tab as the gateway lists it: a harness (a tmux window Seal runs or
 * adopted), a raw shell, or a tab showing a session. `label` names a harness
 * that has no session; `status` is `running`, `idle`, `exited` or `orphaned`
 * (kept as sent, so a newer word still shows).
 */
export type OpenTab = {
  index: number
  kind: string
  label: string | null
  status: string
  sessionId: string | null
  /** Its window was renamed or moved outside Seal since Seal last looked. */
  edited: boolean
  /** Seal's last look at it failed, so its status is the one from before. */
  stale: boolean
  /** `spawned` (Seal started it) or `adopted` (it ran before Seal took it over); null when not said. */
  origin: string | null
  /** The command that attaches a terminal to it, when it has a window. */
  attachCommand: string | null
}

const flag: Decoder<boolean> = (v) => v === true

export const openTab: Decoder<OpenTab> = (v, at = '') => {
  const w = obj({
    index: num, kind: str, label: nullable(str), status: str, session_id: nullable(str),
    ext_modified: flag, stale: flag, origin: nullable(str), attach_command: nullable(str),
  })(v, at)
  return {
    index: w.index, kind: w.kind, label: w.label, status: w.status, sessionId: w.session_id,
    edited: w.ext_modified, stale: w.stale, origin: w.origin, attachCommand: w.attach_command,
  }
}

/**
 * One status group of the `lists` snapshot: the sessions a person marked with
 * that status, tab or no tab. Empty groups are left out.
 */
export type StatusSection = { status: ParkingStatus; sessions: SessionInfo[] }

/**
 * The `lists` snapshot: the previous app's sessions in tabs, recent ones and
 * archived ones (all three unchanged), plus the status sections the rail
 * groups from.
 */
export type Lists = {
  tabSessions: SessionInfo[]
  recentSessions: SessionInfo[]
  archivedSessions: SessionInfo[]
  /**
   * Every session, grouped by the status a person set on it. A total projection
   * (tab or no tab), so it overlaps the three fields above by design; it is the
   * only input the rail's sections come from. Empty from a server that predates
   * statuses.
   */
  statusSections?: StatusSection[]
  /** Sessions with a turn under way (as the page head shows it), waiting for a person or not. */
  workingSessionIds: string[]
  /** Sessions waiting for a person (an open question or approval). */
  needsYouSessionIds: string[]
  /** Sessions with an unresolved problem; they stay marked failed until it is resolved. */
  failedSessionIds?: string[]
  /** The open tabs, harnesses among them; empty from a server that doesn't send them. */
  tabs?: OpenTab[]
}

export const lists: Decoder<Lists> = obj({
  tabSessions: arr(sessionInfo),
  recentSessions: arr(sessionInfo),
  archivedSessions: arr(sessionInfo),
  // A server that predates statuses sends none, so the rail's sections are empty
  // rather than the whole list failing to decode.
  statusSections: (v, at) => (v === undefined
    ? []
    : arr((g, gat) => {
        const w = obj({ status: str, sessions: arr(sessionInfo) })(g, gat)
        return { status: parkingStatus(w.status) ?? 'active', sessions: w.sessions }
      })(v, at)),
  workingSessionIds: (v, at) => (v === undefined ? [] : arr(str)(v, at)),
  needsYouSessionIds: (v, at) => (v === undefined ? [] : arr(str)(v, at)),
  failedSessionIds: (v, at) => (v === undefined ? [] : arr(str)(v, at)),
  // A tab that can't be read is left out rather than losing the whole list.
  tabs: (v) => (Array.isArray(v) ? v.flatMap((t) => { try { return [openTab(t)] } catch { return [] } }) : []),
})

/**
 * The session with this id, wherever it is listed. The status sections are
 * searched too: a parked session may be reachable from there alone, and
 * without it its title, agent, model and token count would be lost.
 */
export function findSession(l: Lists, id: string): SessionInfo | undefined {
  const sections = l.statusSections ?? []
  return [
    ...l.tabSessions,
    ...l.recentSessions,
    ...l.archivedSessions,
    ...sections.flatMap((g) => g.sessions),
  ].find((s) => s.id === id)
}

/** The title a person gave the session, else the best one Seal can offer. */
export function sessionTitle(s: SessionInfo): string {
  return s.description || s.autoSummary || s.firstMessageSnippet || s.agent || 'New session'
}
