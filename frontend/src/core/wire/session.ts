import { arr, nullable, num, obj, str, type Decoder } from '../decode'
import type { ToolCalls } from '../sessions/toolCalls'

/**
 * What a person has decided about a session's fate: `on_hold` (parked
 * deliberately), `done` or `abandoned` (finished), or `active` for one still in
 * play. Stored by Seal, not the browser.
 *
 * Not named `status`: the codebase already uses that for a turn's live state
 * and a tab's liveness, so two `status` keys on one session would be
 * ambiguous.
 */
export type SessionMark = 'active' | 'on_hold' | 'done' | 'abandoned'

/** Absent or unrecognised reads as `active`, so either side can roll first. */
const mark: Decoder<SessionMark> = (v) =>
  v === 'on_hold' || v === 'done' || v === 'abandoned' ? v : 'active'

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
  /**
   * The session's tool calls: how many succeeded and how many failed, over the
   * whole session. null when no call was counted (a session from before the
   * tally existed, or one that has run no tool). A malformed value reads as
   * null rather than throwing: one bad session must not drop the lists frame.
   */
  toolCalls?: ToolCalls | null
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
  /** Where the session is filed in the rail; absent from a server that doesn't say. */
  mark: SessionMark
}

/** A count the page can use: a non-negative whole number. */
const isCount = (v: unknown): v is number => typeof v === 'number' && Number.isInteger(v) && v >= 0

/**
 * The gateway's tally, or null. Lenient on purpose: `sessionInfo` is decoded
 * inside `arr(sessionInfo)`, and `createLiveLists` swallows a decode throw as
 * "a damaged frame changes nothing" — so one session with a bad tally would
 * drop the whole lists frame and freeze the sidebar for every session. An
 * unusable value is "no figures", never a throw.
 */
const toolCalls: Decoder<ToolCalls | null> = (v) => {
  if (typeof v !== 'object' || v === null) return null
  const o = v as Record<string, unknown>
  return isCount(o.ok) && isCount(o.failed) ? { ok: o.ok, failed: o.failed } : null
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
  toolCalls,
  lastEntryId: nullable(str),
  lastEntryAt: nullable(str),
  branchedFrom: nullable(str),
  machine: nullable(str),
  sealFrontMatter: (v) => v !== false,
  agentFile: nullable(str),
  mark,
})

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

/** The `lists` snapshot: sessions in tabs, recent ones, archived ones, and which are working. */
export type Lists = {
  tabSessions: SessionInfo[]
  recentSessions: SessionInfo[]
  archivedSessions: SessionInfo[]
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
  workingSessionIds: (v, at) => (v === undefined ? [] : arr(str)(v, at)),
  needsYouSessionIds: (v, at) => (v === undefined ? [] : arr(str)(v, at)),
  failedSessionIds: (v, at) => (v === undefined ? [] : arr(str)(v, at)),
  // A tab that can't be read is left out rather than losing the whole list.
  tabs: (v) => (Array.isArray(v) ? v.flatMap((t) => { try { return [openTab(t)] } catch { return [] } }) : []),
})

export function findSession(l: Lists, id: string): SessionInfo | undefined {
  return [...l.tabSessions, ...l.recentSessions, ...l.archivedSessions].find((s) => s.id === id)
}

/** The title a person gave the session, else the best one Seal can offer. */
export function sessionTitle(s: SessionInfo): string {
  return s.description || s.autoSummary || s.firstMessageSnippet || s.agent || 'New session'
}
