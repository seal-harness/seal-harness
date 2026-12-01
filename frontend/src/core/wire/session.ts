import { arr, nullable, num, obj, str, type Decoder } from '../decode'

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
})

/** The `lists` snapshot: sessions in tabs, recent ones, archived ones, and which are working. */
export type Lists = {
  tabSessions: SessionInfo[]
  recentSessions: SessionInfo[]
  archivedSessions: SessionInfo[]
  thinkingSessionIds: string[]
  /** Sessions waiting for a person (an open question or approval). */
  needsYouSessionIds: string[]
  /** Sessions with an unresolved problem; they stay marked failed until it is resolved. */
  failedSessionIds?: string[]
}

export const lists: Decoder<Lists> = obj({
  tabSessions: arr(sessionInfo),
  recentSessions: arr(sessionInfo),
  archivedSessions: arr(sessionInfo),
  thinkingSessionIds: arr(str),
  needsYouSessionIds: (v, at) => (v === undefined ? [] : arr(str)(v, at)),
  failedSessionIds: (v, at) => (v === undefined ? [] : arr(str)(v, at)),
})

export function findSession(l: Lists, id: string): SessionInfo | undefined {
  return [...l.tabSessions, ...l.recentSessions, ...l.archivedSessions].find((s) => s.id === id)
}

/** The title a person gave the session, else the best one Seal can offer. */
export function sessionTitle(s: SessionInfo): string {
  return s.description || s.autoSummary || s.firstMessageSnippet || s.agent || 'New session'
}
