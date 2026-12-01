import { arr, bool, DecodeError, nullable, num, obj, str, type Decoder } from '../decode'
import type { Ports } from '../ports'
import { request, type Result } from './client'

/**
 * One schedule: a message sent to an agent whenever its five-part schedule
 * text matches. Times are the gateway's ISO strings. `nextRun` is only
 * known when the schedule was read on its own (`getSchedule`). `version`
 * is Seal's version of its edited parts and on/off state, when Seal sends
 * one; a recorded run leaves it as it is.
 */
export type Schedule = {
  id: string
  name: string
  schedule: string
  /** Null: the gateway uses UTC. */
  timezone: string | null
  message: string
  /** Null: Seal's default agent. */
  agentId: string | null
  enabled: boolean
  lastRun: string | null
  runs: number
  failuresInARow: number
  nextRun?: string | null
  version?: string
}

const raw = obj({
  id: str,
  name: str,
  schedule: str,
  timezone: nullable(str),
  prompt: str,
  agent_def_id: nullable(str),
  enabled: bool,
  last_fire: nullable(str),
  run_count: nullable(num),
  consecutive_failures: nullable(num),
  version: nullable(str),
})

export const schedule: Decoder<Schedule> = (v, at) => {
  const s = raw(v, at)
  const out: Schedule = {
    id: s.id,
    name: s.name,
    schedule: s.schedule,
    timezone: s.timezone,
    message: s.prompt,
    agentId: s.agent_def_id,
    enabled: s.enabled,
    lastRun: s.last_fire,
    runs: s.run_count ?? 0,
    failuresInARow: s.consecutive_failures ?? 0,
    ...(s.version ? { version: s.version } : {}),
  }
  if (typeof v === 'object' && v !== null && 'next_fire' in v) out.nextRun = nullable(str)((v as { next_fire: unknown }).next_fire, 'next_fire')
  return out
}

const path = (id: string) => `/api/cron/${encodeURIComponent(id)}`

export const listSchedules = (ports: Ports): Promise<Result<Schedule[]>> =>
  request(ports, { method: 'GET', path: '/api/cron' }, arr(schedule))

/** One schedule with its next run. */
export const getSchedule = (ports: Ports, id: string): Promise<Result<Schedule>> =>
  request(ports, { method: 'GET', path: path(id) }, schedule)

/** The parts of a schedule that can be changed. A part left out stays as it is. */
export type ScheduleChange = Partial<{ name: string; schedule: string; timezone: string; agentId: string; message: string; enabled: boolean }>

function wireChange(c: ScheduleChange): Record<string, unknown> {
  const out: Record<string, unknown> = {}
  if (c.name !== undefined) out.name = c.name
  if (c.schedule !== undefined) out.schedule = c.schedule
  if (c.timezone !== undefined) out.timezone = c.timezone
  if (c.agentId !== undefined) out.agent_def_id = c.agentId
  if (c.message !== undefined) out.prompt = c.message
  if (c.enabled !== undefined) out.enabled = c.enabled
  return out
}

/**
 * Change some parts of a schedule; answers with the schedule as stored,
 * with its next run. With `ifVersion`, Seal refuses the change when the
 * schedule's edited parts or on/off state changed since that version was read.
 */
export const updateSchedule = (ports: Ports, id: string, change: ScheduleChange, ifVersion?: string): Promise<Result<Schedule>> =>
  request(ports, { method: 'PUT', path: path(id), body: { ...wireChange(change), ...(ifVersion ? { if_version: ifVersion } : {}) } }, schedule)

/** A new schedule. An empty time zone or agent is left out: UTC and the default agent. */
export type NewSchedule = { name: string; schedule: string; timezone: string; agentId: string; message: string; enabled: boolean }

export const createSchedule = (ports: Ports, n: NewSchedule): Promise<Result<Schedule>> =>
  request(ports, {
    method: 'POST',
    path: '/api/cron',
    body: {
      name: n.name,
      schedule: n.schedule,
      prompt: n.message,
      enabled: n.enabled,
      ...(n.timezone ? { timezone: n.timezone } : {}),
      ...(n.agentId ? { agent_def_id: n.agentId } : {}),
    },
  }, schedule)

export const deleteSchedule = (ports: Ports, id: string): Promise<Result<null>> =>
  request(ports, { method: 'DELETE', path: path(id) }, () => null)

/** How a run stands. A failed run says only that; Seal sends no reason. */
export type RunStatus = 'pending' | 'running' | 'completed' | 'failed'

/** One run of a schedule. `sessionId` is null until the run has a session. */
export type ScheduleRun = { startedAt: string; endedAt: string | null; status: RunStatus; sessionId: string | null; manual: boolean }

const runStatus: Decoder<RunStatus> = (v, at) => {
  const s = str(v, at)
  if (s === 'pending' || s === 'running' || s === 'completed' || s === 'failed') return s
  throw new DecodeError(`${at ?? 'status'}: unknown run status`)
}

const run: Decoder<ScheduleRun> = (v, at) => {
  const r = obj({ startedAt: str, endedAt: nullable(str), status: runStatus, sessionId: nullable(str), manual: nullable(bool) })(v, at)
  return { ...r, manual: r.manual ?? false }
}

/** A schedule's runs, newest first; only runs since the schedule was made. */
export const listScheduleRuns = (ports: Ports, id: string): Promise<Result<ScheduleRun[]>> =>
  request(ports, { method: 'GET', path: `${path(id)}/runs` }, (v, at) => obj({ runs: arr(run) })(v, at).runs)

/**
 * Seal's verdict on a schedule and time zone: the next three runs when they
 * can be used, else the code of what is wrong (`invalid_schedule`,
 * `unknown_time_zone`). An empty list: the schedule never matches a real date.
 */
export type SchedulePreview = { valid: true; nextRuns: string[] } | { valid: false; code: string }

const preview: Decoder<SchedulePreview> = (v, at) => {
  const p = obj({ valid: bool })(v, at)
  if (p.valid) return { valid: true, nextRuns: obj({ nextRuns: arr(str) })(v, at).nextRuns }
  return { valid: false, code: obj({ code: str })(v, at).code }
}

/** Ask Seal about a schedule and time zone. Nothing is saved. An empty zone is UTC. */
export const previewSchedule = (ports: Ports, schedule: string, timezone: string): Promise<Result<SchedulePreview>> =>
  request(ports, { method: 'POST', path: '/api/cron/preview', body: { schedule, ...(timezone ? { timezone } : {}) } }, preview)


/** What Run now started, or the run a repeated change id started before. */
export type RunNowAnswer = { duplicate: boolean; run: ScheduleRun }

/** Start one run now. The same `changeId` again starts nothing new. */
export const runScheduleNow = (ports: Ports, id: string, changeId: string): Promise<Result<RunNowAnswer>> =>
  request(ports, { method: 'POST', path: `${path(id)}/run`, body: { changeId } }, obj({ duplicate: bool, run }))
