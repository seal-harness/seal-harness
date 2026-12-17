import { arr, bool, nullable, num, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

/**
 * One sub-agent the session started, as `GET /api/sessions/:id/subagents`
 * reports it.
 *
 * `state` is the gateway's projection of the child's own `ChildStatus` — one
 * word from a closed set. The client renders it and never derives it: the
 * inputs (the stored status, the live registry status) live on the server, and
 * a second projection here would be a second set of rules to keep in step.
 *
 * `state: null` is real and means "no readable record" — a child from before
 * records existed, or a corrupt one. Such a row is still listed and still
 * opens; it just has no word, and the tally says how many there are.
 */
export type SubagentState = 'starting' | 'running' | 'done' | 'failed' | 'stopped'

export type Subagent = {
  agent: string
  /** What it ran on, for the failed row's words and the child page's summary. */
  provider: string | null
  model: string | null
  childSession: string
  parentSession: string
  depth: number
  state: SubagentState | null
  startedAt: string
  endedAt: string | null
  cause: string | null
  activity: { tool: string; line: string } | null
  transcript: 'available' | 'missing'
}

export type SubagentList = { agents: Subagent[]; truncated: boolean }

const state: Decoder<SubagentState | null> = (v, at = '') => {
  if (v === null || v === undefined) return null
  const s = str(v, at)
  return s === 'starting' || s === 'running' || s === 'done' || s === 'failed' || s === 'stopped'
    ? s
    : (() => { throw new Error(`${at}: unknown sub-agent state ${s}`) })()
}

const activity = obj({ tool: str, line: str })

const transcript: Decoder<'available' | 'missing'> = (v, at = '') => {
  const s = str(v, at)
  return s === 'available' || s === 'missing' ? s : 'missing'
}

export const subagent: Decoder<Subagent> = obj({
  agent: str,
  provider: nullable(str),
  model: nullable(str),
  childSession: str,
  parentSession: str,
  depth: num,
  state,
  startedAt: str,
  endedAt: nullable(str),
  cause: nullable(str),
  activity: nullable(activity),
  transcript,
})

export const subagentList: Decoder<SubagentList> = obj({ agents: arr(subagent), truncated: bool })

/** Every sub-agent the session started, shallowest first. */
export const listSubagents = (ports: Ports, sessionId: string): Promise<Result<SubagentList>> =>
  request(ports, { method: 'GET', path: `/api/sessions/${encodeURIComponent(sessionId)}/subagents` }, subagentList)

/** Stop one sub-agent and everything it started. Resolves even when it had already ended. */
export const stopSubagent = (ports: Ports, sessionId: string, childSession: string): Promise<Result<unknown>> =>
  request(
    ports,
    { method: 'POST', path: `/api/sessions/${encodeURIComponent(sessionId)}/subagents/${encodeURIComponent(childSession)}/stop` },
    (v) => v,
  )

/**
 * Start a new run of the same agent with the same goal.
 *
 * Refused by the gateway (409) when the run recorded no goal — one that
 * predates goal capture cannot be repeated faithfully, and re-running it with
 * an empty task would be a button that lies about what it did.
 */
export const againSubagent = (ports: Ports, sessionId: string, childSession: string): Promise<Result<unknown>> =>
  request(
    ports,
    { method: 'POST', path: `/api/sessions/${encodeURIComponent(sessionId)}/subagents/${encodeURIComponent(childSession)}/again` },
    (v) => v,
  )
