import { arr, bool, nullable, num, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

export type StartedBy = 'web' | 'schedule' | 'channel' | 'background' | 'unknown'

/** One problem: failures of the same kind from the same source, grouped. */
export type ProblemItem = {
  id: string
  /** `label`: the schedule's name; sessions have none. */
  source: { kind: string; id: string; label: string | null; available: boolean }
  cause: { code: string; headline: string }
  startedBy: StartedBy
  firstAt: string
  lastAt: string
  count: number
  sessionId: string | null
  entryId: string | null
  ref: string | null
  providerType: string | null
  /**
   * The failure's own text (a provider's answer, an exception's message),
   * cleaned of secrets by the server. Plain text, never markup; null when the
   * server has none. Not part of the copied report.
   */
  detail: string | null
}

export type ProblemCounts = { unresolved: number; resolved: number; unresolvedSince: number | null }

export type ProblemsReply = {
  version: number
  counts: ProblemCounts
  /** The kinds of failure this server records. */
  sources: string[]
  items: ProblemItem[]
  nextBefore: string | null
}

const STARTED: readonly StartedBy[] = ['web', 'schedule', 'channel', 'background', 'unknown']

/** Anything other than the five known values reads as `unknown`, so nothing is guessed. */
const startedBy: Decoder<StartedBy> = (v) => STARTED.find((s) => s === v) ?? 'unknown'

const item: Decoder<ProblemItem> = obj({
  id: str,
  source: obj({ kind: str, id: str, label: nullable(str), available: bool }),
  cause: obj({ code: str, headline: str }),
  startedBy,
  firstAt: str,
  lastAt: str,
  count: num,
  sessionId: nullable(str),
  entryId: nullable(str),
  ref: nullable(str),
  providerType: nullable(str),
  detail: nullable(str),
})

const reply: Decoder<ProblemsReply> = obj({
  version: num,
  counts: obj({ unresolved: num, resolved: num, unresolvedSince: nullable(num) }),
  sources: arr(str),
  items: (v, at) => (v === undefined ? [] : arr(item)(v, at)),
  nextBefore: nullable(str),
})

export type ProblemsQuery = {
  state: 'unresolved' | 'resolved'
  /** Only problems whose last failure is later; also asks for `counts.unresolvedSince`. */
  since?: string
  /** 0 asks for the counts only. */
  limit: number
  /** `nextBefore` from the previous page, unchanged. */
  before?: string
}

export function getProblems(ports: Ports, q: ProblemsQuery): Promise<Result<ProblemsReply>> {
  const params = new URLSearchParams({ state: q.state, limit: String(q.limit) })
  if (q.since !== undefined) params.set('since', q.since)
  if (q.before !== undefined) params.set('before', q.before)
  return request(ports, { method: 'GET', path: `/api/problems?${params.toString()}` }, reply)
}

export type BuildInfo = { version: string; commit: string; system: string }

/** This build's version, commit and system, for a report. */
export const getVersion = (ports: Ports): Promise<Result<BuildInfo>> =>
  request(ports, { method: 'GET', path: '/api/version' }, obj({ version: str, commit: str, system: str }))
